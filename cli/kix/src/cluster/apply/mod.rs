//! Apply resources with server-side apply and local DAG change detection.
//!
//! Uses server-side apply (`Patch::Apply`) under the Kix cluster's own field
//! manager ([`super::field_manager`]).
//! Change detection diffs two sets of stamped manifests locally by comparing
//! object hashes, without querying the live cluster. [`changed`] decides
//! whether a changed object is applied in place or replaced: deleted and
//! created again.

mod ssa;
#[cfg(test)]
mod tests;

use std::borrow::Borrow;
use std::collections::{HashMap, HashSet};

use crate::manifest::fixed::{FixedChange, FixedFields, Stored};
use crate::manifest::hash::object_hash;
use crate::manifest::keys;
use crate::manifest::kinds::{self, GroupKind};
use crate::manifest::lifecycle::{self, lifecycle_of};
#[cfg(test)]
use crate::manifest::types::CLUSTER_SCOPED;
use crate::manifest::types::ResourceId;
use serde_json::Value;

pub use ssa::{ApplyAction, ApplyError, ApplyPreview, namespaceless};
pub(crate) use ssa::{
    ApplyResult, Seg, TAKEOVER_ATTEMPTS, Takeover, Takes, apply_resource, bound_to, ceded_fields,
    classify_apply_error, conflict_paths, covered_part, covers, forced_manifest, remove_covered,
    remove_path, takes_back,
};
#[cfg(test)]
use ssa::{
    conflict_error, is_immutable_field_message, is_stored_version_message, parse_path,
    string_data_as_data, without_ceded_conflicts,
};

/// Return `true` if `manifest` is a `Job` with `kix.run/rerun: on-change`.
///
/// Only `Job` resources support the rerun rule because rerunning deletes the
/// live object before re-creating it; deleting a rollout-based workload such as
/// a `Deployment` would cause an outage rather than a retry.
pub(crate) fn wants_rerun(manifest: &Value) -> bool {
    GroupKind::of_manifest(manifest) == kinds::JOB
        && manifest
            .pointer("/metadata/annotations")
            .and_then(|a| a.get(keys::RERUN))
            .and_then(Value::as_str)
            == Some(keys::RERUN_ON_CHANGE)
}

/// Why a Job under the rerun rule runs again.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RerunReason {
    /// No build this cluster ran has it, so there is normally nothing to
    /// delete first.
    New,
    /// Its `kix.run/rerun-hash` differs from the one it was last deployed
    /// with, or Kix has no record of that value.
    Changed,
    /// Its live object shows that its last run failed.
    LastRunFailed,
}

impl RerunReason {
    /// Return the reason as the deploy log and the plan state it.
    pub fn as_str(self) -> &'static str {
        match self {
            RerunReason::New => "new to this cluster",
            RerunReason::Changed => "changed since the last run",
            RerunReason::LastRunFailed => "the last run failed",
        }
    }
}

/// Why a deploy replaces an object: deletes it and creates it again under
/// the same name.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ReplaceReason {
    /// A Job under the rerun rule runs again.
    Rerun(RerunReason),
    /// The build changes fields that Kubernetes does not let change on a
    /// live object.
    FixedFields(FixedChange),
}

impl ReplaceReason {
    /// Return the reason a Job runs again, when that is why it is replaced.
    pub fn rerun(&self) -> Option<RerunReason> {
        match self {
            ReplaceReason::Rerun(reason) => Some(*reason),
            ReplaceReason::FixedFields(_) => None,
        }
    }

    /// Return the fixed fields that changed, when that is why the object is
    /// replaced.
    pub fn fixed(&self) -> Option<&FixedChange> {
        match self {
            ReplaceReason::Rerun(_) => None,
            ReplaceReason::FixedFields(change) => Some(change),
        }
    }
}

/// Change action determined by diffing the old and new activations.
#[derive(Debug, Clone)]
pub enum ChangeAction {
    /// Resource is new or changed and needs to be applied.
    Apply(Value),
    /// Resource is deleted and created again, because it cannot change in
    /// place or because it is a Job that runs again.
    Replace(Value, ReplaceReason),
    /// Resource is unchanged and can be skipped.
    Skip(ResourceId),
    /// Resource exists in the old activation but not the new one and is a
    /// candidate for pruning.
    Orphan(ResourceId),
}

impl ChangeAction {
    /// Return why this action replaces the object, if it does.
    pub fn replace_reason(&self) -> Option<&ReplaceReason> {
        match self {
            ChangeAction::Replace(_, reason) => Some(reason),
            _ => None,
        }
    }

    /// Return the manifest this action writes, if it writes one.
    pub fn written(&self) -> Option<&Value> {
        match self {
            ChangeAction::Apply(m) | ChangeAction::Replace(m, _) => Some(m),
            ChangeAction::Skip(_) | ChangeAction::Orphan(_) => None,
        }
    }
}

/// Return the `kix.run/rerun-hash` annotation from a manifest, if present.
fn manifest_rerun_hash(manifest: &Value) -> Option<&str> {
    manifest
        .pointer("/metadata/annotations")
        .and_then(|a| a.get(keys::RERUN_HASH))
        .and_then(Value::as_str)
}

/// What the cluster's deployed state holds for an object.
#[derive(Debug, Clone, Copy)]
pub(crate) enum Deployed<'a> {
    /// Nothing: the object is new to the cluster.
    Nothing,
    /// The object. `rerun_hash` is the `kix.run/rerun-hash` it was deployed
    /// with, and `fixed` the hashes of its fixed fields. Each is `None`
    /// when Kix has no record of it.
    Object {
        rerun_hash: Option<&'a str>,
        fixed: Option<&'a Stored>,
    },
}

impl<'a> Deployed<'a> {
    /// Return an object deployed with `rerun_hash`, whose fixed fields Kix
    /// has no record of.
    pub(crate) fn rerun_hash(rerun_hash: Option<&'a str>) -> Deployed<'a> {
        Deployed::Object {
            rerun_hash,
            fixed: None,
        }
    }
}

/// Return the action for `manifest`, which is new, differs from what was
/// last deployed, or is a Job whose last run failed. This is the one place
/// that decides whether a changed object is applied in place or replaced.
///
/// A Job under the rerun rule is replaced when `last_run_failed` says its
/// live object failed, which the plan reads from the cluster (see
/// `DeployPlan::rerun_failed`). A new Job takes the same path, so the
/// engine replaces a Job of that name that no build recorded. Otherwise the
/// Job is replaced when its `kix.run/rerun-hash` differs from the value
/// `deployed` holds. A change that leaves its own content alone, such as a
/// new label on its namespace, applies it in place. A Job that a release
/// before 0.10 deployed has no old value and is replaced.
///
/// Any other object is replaced when the build records another value for
/// one of its fixed fields than `deployed` holds
/// ([`FixedFields::changed_from`]). An object whose fixed fields Kix has no
/// record of is applied in place, and Kubernetes refuses the apply if it
/// changes one.
pub(crate) fn changed(
    manifest: &Value,
    deployed: Deployed<'_>,
    last_run_failed: bool,
) -> ChangeAction {
    if !wants_rerun(manifest) {
        let Deployed::Object {
            fixed: Some(stored),
            ..
        } = deployed
        else {
            return ChangeAction::Apply(manifest.clone());
        };
        return match FixedFields::of(manifest).and_then(|new| new.changed_from(stored)) {
            Some(change) => {
                ChangeAction::Replace(manifest.clone(), ReplaceReason::FixedFields(change))
            }
            None => ChangeAction::Apply(manifest.clone()),
        };
    }
    let content = manifest_rerun_hash(manifest);
    let reason = match deployed {
        _ if last_run_failed => RerunReason::LastRunFailed,
        Deployed::Nothing => RerunReason::New,
        Deployed::Object { rerun_hash, .. } if rerun_hash.is_none() || content != rerun_hash => {
            RerunReason::Changed
        }
        Deployed::Object { .. } => return ChangeAction::Apply(manifest.clone()),
    };
    ChangeAction::Replace(manifest.clone(), ReplaceReason::Rerun(reason))
}

/// Return how a deploy of `manifest` changes the same object of an older
/// build, `old` ([`changed`]).
fn changed_from(manifest: &Value, old: &Value) -> ChangeAction {
    let fixed = FixedFields::of(old).map(|f| f.stored());
    let deployed = Deployed::Object {
        rerun_hash: manifest_rerun_hash(old),
        fixed: fixed.as_ref(),
    };
    changed(manifest, deployed, false)
}

/// Return the replaces a deploy of the build `new` makes for a fixed field
/// when the cluster runs the build `old`. A comparison that reads the cluster
/// uses [`crate::plan::fixed_replaces`].
pub fn fixed_replaces_between_builds(
    new: &[impl Borrow<Value>],
    old: &[impl Borrow<Value>],
) -> Vec<ChangeAction> {
    let old: HashMap<ResourceId, &Value> = old
        .iter()
        .map(Borrow::borrow)
        .map(|m| (ResourceId::from_value(m), m))
        .collect();
    new.iter()
        .map(Borrow::borrow)
        .filter_map(|m| Some(changed_from(m, old.get(&ResourceId::from_value(m))?)))
        .filter(|action| action.replace_reason().is_some_and(|r| r.fixed().is_some()))
        .collect()
}

/// Detect changes by diffing two sets of stamped manifests locally.
///
/// Matches resources by Kubernetes identity ([`ResourceId`]) and compares
/// their object hashes ([`crate::manifest::hash::object_hash`]), which a
/// deploy compares too: an object whose dependencies changed and whose own
/// manifest did not is skipped. An import marker is always skipped, because
/// Kix writes nothing for it. Returns [`ChangeAction::Apply`],
/// [`ChangeAction::Replace`], or [`ChangeAction::Skip`] for each manifest in
/// `new_manifests` ([`changed`]), followed by
/// [`ChangeAction::Orphan`] for prunable resources present in
/// `old_manifests` but absent from `new_manifests`. Pass the manifests of
/// builds only, as the offline plan does: the deployed build from this
/// machine's cache.
pub(crate) fn detect_changes(
    new_manifests: &[Value],
    old_manifests: &[Value],
) -> Vec<ChangeAction> {
    // Keep the previous deploy's Activation record in this index so an
    // unchanged build (same record name and hash) produces Skip and can
    // short-circuit; records are excluded from the orphan set below.
    let old_by_k8s_id: HashMap<ResourceId, &Value> = old_manifests
        .iter()
        .map(|m| (ResourceId::from_value(m), m))
        .collect();

    let mut matched_old_ids: HashSet<ResourceId> = HashSet::new();
    let mut actions: Vec<ChangeAction> = Vec::new();

    for manifest in new_manifests {
        let rid = ResourceId::from_value(manifest);
        // Kix writes nothing for an import marker.
        if !lifecycle::makes(manifest) {
            actions.push(ChangeAction::Skip(rid));
            continue;
        }

        match old_by_k8s_id.get(&rid) {
            Some(old) if object_hash(old) == object_hash(manifest) => {
                matched_old_ids.insert(rid.clone());
                actions.push(ChangeAction::Skip(rid));
            }
            Some(old) => {
                matched_old_ids.insert(rid);
                actions.push(changed_from(manifest, old));
            }
            None => {
                actions.push(changed(manifest, Deployed::Nothing, false));
            }
        }
    }

    // Activation records are superseded during finalization rather than
    // pruned here. A build does not make its import markers, so a marker of
    // the old build is no orphan of it.
    for old_manifest in old_manifests {
        if !lifecycle_of(old_manifest).prunable() || !lifecycle::makes(old_manifest) {
            continue;
        }
        let rid = ResourceId::from_value(old_manifest);
        if !matched_old_ids.contains(&rid) {
            actions.push(ChangeAction::Orphan(rid));
        }
    }

    actions
}

/// Return the baseline manifest set combining `active` with any manifests that
/// appear only in `failed`.
///
/// Provides manifests for orphans originating from failed deploys so they can
/// be topologically sorted for pruning and rendered in plan output.
pub(crate) fn baseline_manifests<M: Borrow<Value>>(
    mut active: Vec<M>,
    failed: impl IntoIterator<Item = M>,
) -> Vec<M> {
    let id = |m: &M| ResourceId::from_value(m.borrow());
    let mut seen: HashSet<ResourceId> = active.iter().map(id).collect();
    active.extend(failed.into_iter().filter(|m| seen.insert(id(m))));
    active
}
