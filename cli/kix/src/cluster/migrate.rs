//! Stateful migration pair detection.
//!
//! When a deploy removes an object that holds data and adds another in the
//! same logical slot, the pair represents a data migration the user needs to
//! acknowledge. This module detects and reports pairs without executing the
//! migration.
//!
//! # Logical slot identity
//!
//! A resource's logical slot is its package instance. A build stamps it as
//! the `kix.run/package-namespace` and `kix.run/package` annotations, and
//! its lifecycle as `kix.run/lifecycle`. Kix does not send those to the
//! cluster, so a live object carries them only when an older Kix wrote it.
//! For any other live object, the `slot` of the revision that names it says
//! both ([`Instances`]).
//!
//! # Which objects pair
//!
//! Both sides must be marked `kix.run/lifecycle = "stateful"`. L7 swaps, cache
//! rebinds, and monitoring storage flips are suppressed because their packages
//! declare `lifecycle = "ephemeral"` (or leave it unset).
//!
//! The mark is stamped on every object of a stateful package, so it does not
//! say which objects hold data. Both sides must also hold data (see
//! [`may_hold_data`]). Renaming a Job, a ConfigMap, or a NetworkPolicy moves
//! no data, so it is a plain replacement. Import markers and the deploy record
//! never pair, since they have no content of their own. A candidate of the
//! same kind is preferred, as a renamed object usually takes its data with
//! it. Two objects of different kinds also pair, which covers moving a
//! database from a StatefulSet to an operator's custom resource, or from one
//! operator to another.
//!
//! # Which objects hold data
//!
//! The library marks objects `kix.run/holds-data`. A custom resource carries
//! its kind's `holdsData` declaration, which a stateful package's custom
//! resources must have. A PersistentVolumeClaim, a PersistentVolume, and a
//! StatefulSet with claim templates are marked `"true"`. Other built-in
//! objects carry no mark. An object without one, such as chart output or an
//! object built by an older Kix, falls back to its storage shape and API
//! group, and a custom resource without a mark is assumed to hold data
//! ([`DataHeld::NotDeclared`]). A pair Kix cannot judge is reported, because
//! a false alarm costs a flag and a missed migration costs the data. Lists
//! of deletes show the assumption in different words from a known answer.
//!
//! # Older versions on newer data
//!
//! An object whose build takes its data back to an older version
//! ([`super::data_version`]) is a pair of that one object with itself. The
//! deploy keeps the data, and the older software may fail to open it or
//! damage it, so the same acceptance covers it.
//!
//! Detection does not select a migration strategy, schedule migration steps,
//! or remove resources from the Apply and Orphan action sets.

use std::borrow::Borrow;
use std::collections::{BTreeSet, HashMap, HashSet};

use serde_json::Value;

use crate::cluster::revision::{Revision, Slot};
use crate::manifest::keys;
use crate::manifest::lifecycle::{Lifecycle, lifecycle_of};
use crate::manifest::types::{self, ResourceId};

use super::apply::ChangeAction;
use super::data_version::{OlderDataVersion, data_version};
use super::scheduler::INLINE_BEST_EFFORT_TIMEOUT;

/// The lifecycle value for resources whose data requires migration.
const LIFECYCLE_STATEFUL: &str = "stateful";

/// A pairing of an about-to-be-removed stateful resource with an
/// about-to-be-added replacement in the same logical slot. A deploy that
/// replaces an object under its own name, and deletes its data with it, is
/// a pair whose `source` and `target` are that one object
/// ([`replaces_losing_data`]). So is a deploy that takes an object's data
/// back to an older version ([`goes_back`]).
#[derive(Debug, Clone)]
pub struct MigrationPair {
    /// The logical slot (`namespace/instance`), stable across closures.
    pub slot: String,
    /// Resource being removed from the cluster (source of data).
    pub source: ResourceId,
    /// Resource being added to the cluster (target of data).
    pub target: ResourceId,
    /// Human-readable reason derived from what changed between source and target.
    pub reason: String,
    /// The fixed fields whose change makes the deploy delete `source` and
    /// create it again under the same name. Empty for a pair of two names.
    pub replaced: Vec<String>,
    /// The two versions when the build takes the data of `source` back to an
    /// older one. The object then keeps its data, and `replaced` is empty.
    pub older_data: Option<OlderDataVersion>,
}

impl MigrationPair {
    /// Format a one-line summary for CLI output.
    pub fn summary(&self) -> String {
        format!(
            "{slot}: {src_kind}/{src_name} -> {tgt_kind}/{tgt_name} ({reason})",
            slot = self.slot,
            src_kind = self.source.kind,
            src_name = self.source.name,
            tgt_kind = self.target.kind,
            tgt_name = self.target.name,
            reason = self.reason,
        )
    }
}

/// The package instance and lifecycle that revisions give each object they
/// name. A migration pair reads them for a live object, which carries no
/// instance note unless an older Kix wrote it.
#[derive(Debug, Clone, Default)]
pub struct Instances(HashMap<ResourceId, InstanceOf>);

#[derive(Debug, Clone)]
struct InstanceOf {
    /// The instance, keyed `namespace/instance`.
    slot: String,
    lifecycle: Option<String>,
}

impl Instances {
    /// Return the instance and lifecycle the instance revisions among
    /// `revisions` give each of their objects.
    pub fn of_revisions<'a>(revisions: impl IntoIterator<Item = &'a Revision>) -> Instances {
        let mut out = HashMap::new();
        for revision in revisions {
            let Slot::Instance {
                namespace,
                name,
                lifecycle,
            } = &revision.spec.slot
            else {
                continue;
            };
            for object in &revision.spec.objects {
                out.entry(object.resource_id())
                    .or_insert_with(|| InstanceOf {
                        slot: format!("{namespace}/{name}"),
                        lifecycle: lifecycle.clone(),
                    });
            }
        }
        Instances(out)
    }

    /// Return the `namespace/instance` the revisions give `rid`.
    pub fn instance(&self, rid: &ResourceId) -> Option<&str> {
        self.0.get(rid).map(|of| of.slot.as_str())
    }
}

/// Return the `namespace/instance` of the package instance that owns
/// `manifest`, from its stamped notes or else from `instances`. Return
/// `None` when no package owns it.
fn slot_of(manifest: &Value, instances: &Instances) -> Option<String> {
    let noted = || {
        let anns = manifest.pointer("/metadata/annotations")?;
        let ns = anns.get(keys::PACKAGE_NAMESPACE).and_then(Value::as_str)?;
        let inst = anns.get(keys::PACKAGE).and_then(Value::as_str)?;
        Some((ns.to_string(), inst.to_string()))
    };
    let (ns, inst) = noted().or_else(|| {
        let of = instances.0.get(&ResourceId::from_value(manifest))?;
        let (ns, inst) = of.slot.split_once('/')?;
        Some((ns.to_string(), inst.to_string()))
    })?;
    if ns == "_cluster" || inst == "_cluster" {
        return None;
    }
    Some(format!("{ns}/{inst}"))
}

/// Return whether the resource can be one side of a migration pair: its
/// package is classified `lifecycle = "stateful"`, by its stamped note or
/// else by `instances`, and it is desired state, not an import marker or the
/// deploy record.
fn is_stateful(manifest: &Value, instances: &Instances) -> bool {
    let lifecycle = keys::get(manifest, keys::LIFECYCLE).or_else(|| {
        instances
            .0
            .get(&ResourceId::from_value(manifest))?
            .lifecycle
            .as_deref()
    });
    lifecycle_of(manifest) == Lifecycle::Desired && lifecycle == Some(LIFECYCLE_STATEFUL)
}

/// Return whether the manifest declares storage of its own. That is a
/// non-empty `spec.volumeClaimTemplates` (StatefulSet), a
/// `spec.resources.requests.storage` (PersistentVolumeClaim), a
/// `spec.capacity.storage` (PersistentVolume), or a
/// `spec.storage` (the shape many database operators use for their cluster
/// resource).
fn holds_data(manifest: &Value) -> bool {
    let declared = |v: Option<&Value>| match v {
        None | Some(Value::Null) => false,
        Some(Value::Array(a)) => !a.is_empty(),
        Some(Value::Object(o)) => !o.is_empty(),
        Some(Value::String(s)) => !s.is_empty(),
        Some(_) => true,
    };
    let Some(spec) = manifest.get("spec") else {
        return false;
    };
    declared(spec.get("volumeClaimTemplates"))
        || declared(spec.pointer("/resources/requests/storage"))
        || declared(spec.pointer("/capacity/storage"))
        || declared(spec.get("storage"))
}

/// Return the object's `kix.run/holds-data` mark, or `None` when it has none
/// or the value is neither `"true"` nor `"false"`.
fn marked_holds_data(manifest: &Value) -> Option<bool> {
    match keys::get(manifest, keys::HOLDS_DATA)? {
        "true" => Some(true),
        "false" => Some(false),
        _ => None,
    }
}

/// What Kix knows about whether an object holds data that deleting it loses.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DataHeld {
    /// The object holds no data.
    No,
    /// The object holds data. Its `kix.run/holds-data` mark says so, or it
    /// has no mark and declares storage.
    Yes,
    /// The object is a custom resource with no `kix.run/holds-data` mark
    /// that declares no storage, such as chart output or an object an older
    /// Kix built. Kix cannot see where it keeps its data, so it may hold
    /// some.
    NotDeclared,
    /// Kix has no manifest of the object: no earlier build names it and
    /// the plan did not read it on the cluster. It may hold data.
    NotRead,
}

impl DataHeld {
    /// Return whether the object holds data or may hold data.
    pub fn may_hold(self) -> bool {
        self != DataHeld::No
    }

    /// Return why Kix gives this answer, as a clause that can follow the
    /// object's name.
    pub fn why(self) -> &'static str {
        match self {
            DataHeld::No => {
                "it is marked as holding no data, or is a built-in resource without storage"
            }
            DataHeld::Yes => "it is marked as holding data or declares storage",
            DataHeld::NotDeclared => {
                "this custom resource declares no storage and has no `holdsData` declaration \
                 (`scope.mkCRD` or `scope.mkCRDRef`)"
            }
            DataHeld::NotRead => {
                "Kix could not read its manifest from the cluster or an earlier build"
            }
        }
    }
}

/// Return what the manifest says about holding data. The
/// `kix.run/holds-data` mark answers when present. Without it, an object
/// that declares storage holds data, whatever its kind. Any other custom
/// resource is [`DataHeld::NotDeclared`], and any other built-in kind holds
/// none.
pub fn data_held(manifest: &Value) -> DataHeld {
    match marked_holds_data(manifest) {
        Some(true) => DataHeld::Yes,
        Some(false) => DataHeld::No,
        None if holds_data(manifest) => DataHeld::Yes,
        None if !types::is_known_api(manifest) => DataHeld::NotDeclared,
        None => DataHeld::No,
    }
}

/// Return whether the manifest holds data or may hold data ([`data_held`]).
pub fn may_hold_data(manifest: &Value) -> bool {
    data_held(manifest).may_hold()
}

/// Return the objects of `rids` that hold data or may hold data, each with
/// which of the two it is ([`data_held`]), judged by the first manifest in
/// `manifests` with the same id. An object with no manifest there is
/// [`DataHeld::NotRead`].
pub fn holding_data(rids: &[ResourceId], manifests: &[Value]) -> HashMap<ResourceId, DataHeld> {
    judge_deletes(rids, manifests)
        .into_iter()
        .filter_map(|(rid, judged)| judged.held.may_hold().then_some((rid, judged.held)))
        .collect()
}

/// What Kix knows about the data an object it deletes holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Judged {
    pub held: DataHeld,
    /// Whether deleting the object deletes the data it holds, as the Kix
    /// library recorded it for the object's kind (`losesData` in the
    /// `kix.run/fixed-fields` record). `None` when its manifest carries no
    /// record.
    pub loses: Option<bool>,
}

impl Judged {
    /// Return whether deleting the object deletes data it holds, or may:
    /// it holds data or Kix cannot tell, and [`data_outcome`] does not say
    /// that the data stays. `volume` is the claim's bound volume, when read.
    pub fn deletes_data(&self, volume: Option<&ClaimVolume>) -> bool {
        self.held.may_hold()
            && data_outcome(self, volume).is_none_or(|o| o.fate == DataFate::Deleted)
    }
}

/// Judge each object of `rids` by the first manifest in `manifests` with
/// the same id ([`data_held`]). An object with no manifest there is
/// [`DataHeld::NotRead`].
pub fn judge_deletes(rids: &[ResourceId], manifests: &[Value]) -> HashMap<ResourceId, Judged> {
    let wanted: HashSet<&ResourceId> = rids.iter().collect();
    let mut judged: HashMap<ResourceId, Judged> = HashMap::new();
    for m in manifests {
        let rid = ResourceId::from_value(m);
        if !wanted.contains(&rid) || judged.contains_key(&rid) {
            continue;
        }
        let loses = crate::manifest::fixed::FixedFields::of(m).map(|f| f.loses_data());
        judged.insert(
            rid,
            Judged {
                held: data_held(m),
                loses,
            },
        );
    }
    for rid in rids {
        judged.entry(rid.clone()).or_insert(Judged {
            held: DataHeld::NotRead,
            loses: None,
        });
    }
    judged
}

/// The volume a PersistentVolumeClaim is bound to, as a plan read it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClaimVolume {
    /// The PersistentVolume's name.
    pub name: String,
    /// Its `spec.persistentVolumeReclaimPolicy`, or `None` when Kix could
    /// not read the volume.
    pub reclaim_policy: Option<String>,
}

/// Read the volume PersistentVolumeClaim `claim` is bound to, with its
/// reclaim policy. Return `None` for any other kind, and for a claim that
/// is not bound or that Kix cannot read. A volume Kix cannot read gives a
/// reclaim policy of `None`. A read with no answer within
/// [`INLINE_BEST_EFFORT_TIMEOUT`] counts as one Kix cannot read.
pub(crate) async fn read_claim_volume(
    resources: &dyn crate::cluster::ops::ResourceIo,
    claim: &ResourceId,
) -> Option<ClaimVolume> {
    if !claim.group.is_empty() || claim.kind != "PersistentVolumeClaim" {
        return None;
    }
    let read = |id| tokio::time::timeout(INLINE_BEST_EFFORT_TIMEOUT, resources.get_live(id));
    let live = read(claim).await.ok()?.ok()??;
    let name = live.pointer("/spec/volumeName")?.as_str()?.to_string();
    let volume = ResourceId::new("", "PersistentVolume", types::CLUSTER_SCOPED, &name);
    let reclaim_policy = match read(&volume).await {
        Ok(Ok(Some(pv))) => pv
            .pointer("/spec/persistentVolumeReclaimPolicy")
            .and_then(Value::as_str)
            .map(str::to_string),
        _ => None,
    };
    Some(ClaimVolume {
        name,
        reclaim_policy,
    })
}

/// What happens to the data an object holds when Kix deletes it.
#[derive(
    Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize, schemars::JsonSchema,
)]
pub struct DataOutcome {
    pub fate: DataFate,
    /// Why, in a sentence that can follow the object's name.
    pub why: String,
}

#[derive(
    Debug, Clone, Copy, PartialEq, Eq, serde::Serialize, serde::Deserialize, schemars::JsonSchema,
)]
#[serde(rename_all = "snake_case")]
pub enum DataFate {
    /// The data goes with the object.
    Deleted,
    /// The data stays on the cluster or in its storage after the delete.
    Kept,
}

/// Return what deleting an object that holds data does to that data, or
/// `None` when Kix cannot tell. The volume a claim is bound to
/// (`volume`) answers for a PersistentVolumeClaim, by its reclaim policy.
/// Otherwise the record the Kix library made for the object's kind
/// answers (`judged.loses`).
pub fn data_outcome(judged: &Judged, volume: Option<&ClaimVolume>) -> Option<DataOutcome> {
    if !judged.held.may_hold() {
        return None;
    }
    if let Some(volume) = volume {
        let name = &volume.name;
        return Some(match volume.reclaim_policy.as_deref() {
            Some("Retain") => DataOutcome {
                fate: DataFate::Kept,
                why: format!(
                    "PersistentVolume {name} stays on the cluster because its reclaim policy is \
                     Retain."
                ),
            },
            Some(policy) => DataOutcome {
                fate: DataFate::Deleted,
                why: format!(
                    "PersistentVolume {name} will also be deleted (reclaim policy {policy})."
                ),
            },
            None => return None,
        });
    }
    match judged.loses? {
        true => Some(DataOutcome {
            fate: DataFate::Deleted,
            why: "Deleting it deletes its stored data.".into(),
        }),
        false => Some(DataOutcome {
            fate: DataFate::Kept,
            why: "Kubernetes keeps the volume claims that hold its data.".into(),
        }),
    }
}

/// Derive a short "why did this change" reason by comparing source and target
/// manifests. PVC storage class and size changes receive specific messages,
/// while other differences use a generic message.
fn derive_reason(source: &Value, target: &Value) -> String {
    let src_kind = source
        .pointer("/kind")
        .and_then(Value::as_str)
        .unwrap_or("?");
    let tgt_kind = target
        .pointer("/kind")
        .and_then(Value::as_str)
        .unwrap_or("?");

    if src_kind != tgt_kind {
        return format!("{src_kind} removed, {tgt_kind} added");
    }

    // PVC-shaped diff hints (works for PersistentVolumeClaim and for CRs
    // that mirror the PVC shape on spec).
    let src_sc = source
        .pointer("/spec/storageClassName")
        .and_then(Value::as_str);
    let tgt_sc = target
        .pointer("/spec/storageClassName")
        .and_then(Value::as_str);
    if src_sc != tgt_sc {
        return format!(
            "storageClass changed: {} -> {}",
            src_sc.unwrap_or("<none>"),
            tgt_sc.unwrap_or("<none>"),
        );
    }

    let src_size = source
        .pointer("/spec/resources/requests/storage")
        .and_then(Value::as_str);
    let tgt_size = target
        .pointer("/spec/resources/requests/storage")
        .and_then(Value::as_str);
    if src_size != tgt_size {
        return format!(
            "size changed: {} -> {}",
            src_size.unwrap_or("?"),
            tgt_size.unwrap_or("?"),
        );
    }

    "content changed".to_string()
}

/// Detect migration pairs from raw stamped manifests. `old_instances` gives
/// the instance and lifecycle of each old object that carries no instance
/// notes, such as a live object this version of Kix wrote.
///
/// Scans `old_manifests` for resources that:
///   1. are lifecycle=stateful desired state (see [`is_stateful`]),
///   2. have a `(namespace, instance)` slot,
///   3. are absent from `new_manifests` under the same Kubernetes identity.
///
/// For each removed stateful resource that may hold data (see
/// [`may_hold_data`]), looks in `new_manifests` for an added stateful
/// resource in the same slot that may hold data and is absent from
/// `old_manifests` under the same K8s identity. A candidate of the same group
/// and kind wins. When one is found, emits a `MigrationPair`.
///
/// This detector runs independently of `detect_changes`, and callers combine
/// their outputs.
pub fn detect_migration_pairs(
    new_manifests: &[impl Borrow<Value>],
    old_manifests: &[impl Borrow<Value>],
    old_instances: &Instances,
) -> Vec<MigrationPair> {
    let none = Instances::default();
    let new_manifests = || new_manifests.iter().map(Borrow::borrow);
    let old_manifests = || old_manifests.iter().map(Borrow::borrow);
    // Index new manifests by K8s identity for "is this removed?" lookups.
    let new_by_k8s_id: HashMap<ResourceId, &Value> = new_manifests()
        .map(|m| (ResourceId::from_value(m), m))
        .collect();

    // Index old manifests by K8s identity for "is this new?" lookups.
    let old_by_k8s_id: HashMap<ResourceId, &Value> = old_manifests()
        .map(|m| (ResourceId::from_value(m), m))
        .collect();

    // Bucket added stateful manifests by slot.
    let mut added_by_slot: HashMap<String, Vec<(ResourceId, &Value)>> = HashMap::new();
    for manifest in new_manifests() {
        if !is_stateful(manifest, &none) || !may_hold_data(manifest) {
            continue;
        }
        let rid = ResourceId::from_value(manifest);
        if old_by_k8s_id.contains_key(&rid) {
            // An unchanged Kubernetes identity means the resource is patched in
            // place rather than replaced.
            continue;
        }
        let Some(slot) = slot_of(manifest, &none) else {
            continue;
        };
        added_by_slot.entry(slot).or_default().push((rid, manifest));
    }

    // Walk removed stateful manifests, match by slot.
    let mut pairs: Vec<MigrationPair> = Vec::new();
    // Track which added entries we've consumed so we don't double-pair.
    let mut consumed: std::collections::HashSet<&ResourceId> = std::collections::HashSet::new();

    for manifest in old_manifests() {
        if !is_stateful(manifest, old_instances) || !may_hold_data(manifest) {
            continue;
        }
        let rid = ResourceId::from_value(manifest);
        if new_by_k8s_id.contains_key(&rid) {
            continue;
        }
        let Some(slot) = slot_of(manifest, old_instances) else {
            continue;
        };
        let Some(candidates) = added_by_slot.get(&slot) else {
            // Removed stateful resource with no replacement in the slot.
            continue;
        };

        let unclaimed = |(target_rid, _): &&(ResourceId, &Value)| !consumed.contains(target_rid);
        let chosen = candidates
            .iter()
            .filter(unclaimed)
            .find(|(target_rid, _)| target_rid.group == rid.group && target_rid.kind == rid.kind)
            .or_else(|| candidates.iter().find(|c| unclaimed(c)));

        let Some((target_rid, target_manifest)) = chosen else {
            continue;
        };

        consumed.insert(target_rid);

        let reason = derive_reason(manifest, target_manifest);
        pairs.push(MigrationPair {
            slot,
            source: rid,
            target: target_rid.clone(),
            reason,
            replaced: Vec::new(),
            older_data: None,
        });
    }

    pairs
}

/// The stateful migrations a runner may make.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Accepted {
    /// None. Every pair stops the deploy.
    Nothing,
    /// Every pair of the plan the person running the command was shown, as
    /// `--accept-migrations` accepts them.
    Shown,
    /// The pairs whose objects are all in this set, as an Activation
    /// record lists them for the operator
    /// ([`crate::cluster::activation::accepted_replaces`]).
    Objects(BTreeSet<ResourceId>),
}

/// Return the pairs of `pairs` that stop a deploy: those the person who
/// runs it did not accept. Every runner asks here whether it may make a
/// stateful replacement.
pub fn refused<'a>(pairs: &'a [MigrationPair], accepted: &Accepted) -> Vec<&'a MigrationPair> {
    pairs
        .iter()
        .filter(|pair| match accepted {
            Accepted::Nothing => true,
            Accepted::Shown => false,
            Accepted::Objects(objects) => {
                !(objects.contains(&pair.source) && objects.contains(&pair.target))
            }
        })
        .collect()
}

/// Return the objects of `pairs` that the operator stops on: those a replace
/// deletes the data of, and those whose data goes back to an older version.
/// A record handed to the operator carries this list when the person
/// accepted the pairs ([`crate::manifest::keys::ACCEPTED_REPLACES`]). A pair
/// of two names is left out, because the operator does not stop on one.
pub fn objects_operator_stops_on(pairs: &[MigrationPair]) -> BTreeSet<ResourceId> {
    pairs
        .iter()
        .filter(|pair| !pair.replaced.is_empty() || pair.older_data.is_some())
        .map(|pair| pair.target.clone())
        .collect()
}

/// Return a pair for each object `changes` replaces whose replace deletes
/// the data it holds, such as a PersistentVolumeClaim whose storage class
/// changed. The deploy stops on these as it stops on any other pair. The
/// slot of an object no package instance owns is its namespace and name.
pub fn replaces_losing_data<'a>(
    changes: impl IntoIterator<Item = &'a ChangeAction>,
) -> Vec<MigrationPair> {
    changes
        .into_iter()
        .filter_map(|action| {
            let ChangeAction::Replace(manifest, reason) = action else {
                return None;
            };
            let change = reason.fixed().filter(|change| change.loses_data)?;
            let rid = ResourceId::from_value(manifest);
            Some(MigrationPair {
                slot: slot_or_name(manifest, &rid),
                source: rid.clone(),
                target: rid,
                reason: format!("{} changed", change.fields.join(", ")),
                replaced: change.fields.clone(),
                older_data: None,
            })
        })
        .collect()
}

/// Return the `namespace/instance` of the package instance that owns
/// `manifest`, or the namespace and name of the object when none does.
pub(crate) fn slot_or_name(manifest: &Value, rid: &ResourceId) -> String {
    slot_of(manifest, &Instances::default())
        .unwrap_or_else(|| format!("{}/{}", rid.namespace, rid.name))
}

/// Return a pair when `manifest`, an object of the new build, takes the data
/// of the same object back to an older version than `current`, the data
/// version the object has before the deploy.
pub fn goes_back(manifest: &Value, current: Option<&str>) -> Option<MigrationPair> {
    let older = OlderDataVersion::of(current, data_version(manifest))?;
    let rid = ResourceId::from_value(manifest);
    Some(MigrationPair {
        slot: slot_or_name(manifest, &rid),
        source: rid.clone(),
        target: rid,
        reason: format!("data version {} -> {}", older.current, older.build),
        replaced: Vec::new(),
        older_data: Some(older),
    })
}

/// Return a pair for each object of `new_manifests` that takes the data of
/// the same object in `old_manifests` back to an older version
/// ([`goes_back`]).
pub fn builds_going_back(
    new_manifests: &[impl Borrow<Value>],
    old_manifests: &[impl Borrow<Value>],
) -> Vec<MigrationPair> {
    let current: HashMap<ResourceId, &str> = old_manifests
        .iter()
        .map(Borrow::borrow)
        .filter_map(|m| Some((ResourceId::from_value(m), data_version(m)?)))
        .collect();
    new_manifests
        .iter()
        .map(Borrow::borrow)
        .filter(|m| data_version(m).is_some())
        .filter_map(|m| goes_back(m, current.get(&ResourceId::from_value(m)).copied()))
        .collect()
}

/// Add the pairs of `older` ([`goes_back`]) to `losing`, the pairs of
/// [`replaces_losing_data`]. An object whose replace deletes its data starts
/// empty, so its version does not matter and only its first pair stays.
pub fn with_older_data(
    mut losing: Vec<MigrationPair>,
    older: impl IntoIterator<Item = MigrationPair>,
) -> Vec<MigrationPair> {
    let emptied: HashSet<ResourceId> = losing.iter().map(|p| p.target.clone()).collect();
    losing.extend(older.into_iter().filter(|p| !emptied.contains(&p.target)));
    losing
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// Every pair stops a deploy until the person who runs it accepts them.
    #[test]
    fn pairs_are_refused_until_they_are_accepted() {
        let pair = MigrationPair {
            slot: "app/store".into(),
            source: ResourceId::new("", "PersistentVolumeClaim", "app", "store"),
            target: ResourceId::new("", "PersistentVolumeClaim", "app", "store"),
            reason: "spec.storageClassName changed".into(),
            replaced: vec!["spec.storageClassName".into()],
            older_data: None,
        };
        let pairs = [pair];
        assert_eq!(refused(&pairs, &Accepted::Nothing).len(), 1);
        assert!(refused(&pairs, &Accepted::Shown).is_empty());
        assert!(refused(&[], &Accepted::Nothing).is_empty());
    }

    /// A record handed to the operator accepts the replace of each object it
    /// lists and no other, so a plan the operator makes later cannot delete
    /// the data of an object the person was not shown.
    #[test]
    fn a_listed_object_accepts_only_its_own_replace() {
        let replace = |name: &str| {
            let rid = ResourceId::new("", "PersistentVolumeClaim", "app", name);
            MigrationPair {
                slot: format!("app/{name}"),
                source: rid.clone(),
                target: rid,
                reason: "spec.storageClassName changed".into(),
                replaced: vec!["spec.storageClassName".into()],
                older_data: None,
            }
        };
        let seen = [replace("store")];
        let accepted = Accepted::Objects(objects_operator_stops_on(&seen));
        let later = [replace("store"), replace("other")];
        let refused: Vec<&str> = refused(&later, &accepted)
            .iter()
            .map(|p| p.target.name.as_str())
            .collect();
        assert_eq!(refused, ["other"]);
        assert_eq!(
            super::refused(&later, &Accepted::Objects(BTreeSet::new())).len(),
            2
        );
    }

    /// Return the StatefulSet `name` with the data version `version`.
    fn at_version(name: &str, version: Option<&str>) -> Value {
        let mut m = json!({
            "apiVersion": "apps/v1",
            "kind": "StatefulSet",
            "metadata": { "name": name, "namespace": "app", "annotations": {
                (keys::PACKAGE): "store",
                (keys::PACKAGE_NAMESPACE): "app",
            }},
        });
        if let Some(version) = version {
            m["metadata"]["annotations"][keys::DATA_VERSION] = json!(version);
        }
        m
    }

    /// Only an object whose version goes down is a pair, and an object with
    /// no version on either side is not.
    #[test]
    fn a_build_that_goes_back_is_a_pair_of_one_object() {
        let old = [
            at_version("down", Some("9.10")),
            at_version("up", Some("9.9")),
            at_version("same", Some("9.9")),
            at_version("unknown-before", None),
            at_version("unknown-after", Some("9.9")),
            at_version("removed", Some("9.9")),
        ];
        let new = [
            at_version("down", Some("9.9")),
            at_version("up", Some("9.10")),
            at_version("same", Some("9.9")),
            at_version("unknown-before", Some("9.9")),
            at_version("unknown-after", None),
            at_version("added", Some("9.9")),
        ];
        let pairs = builds_going_back(&new, &old);
        assert_eq!(pairs.len(), 1, "{pairs:?}");
        let pair = &pairs[0];
        assert_eq!(pair.source, pair.target);
        assert_eq!(pair.target.name, "down");
        assert_eq!(pair.slot, "app/store");
        assert_eq!(pair.reason, "data version 9.10 -> 9.9");
        let older = pair.older_data.as_ref().unwrap();
        assert_eq!(
            (older.current.as_str(), older.build.as_str()),
            ("9.10", "9.9")
        );
        assert_eq!(refused(&pairs, &Accepted::Nothing).len(), 1);
        let listed = Accepted::Objects(objects_operator_stops_on(&pairs));
        assert!(refused(&pairs, &listed).is_empty());
    }

    /// A replace that deletes the data leaves none to go back with.
    #[test]
    fn an_object_that_loses_its_data_is_listed_once() {
        let back = |name: &str| goes_back(&at_version(name, Some("9.1")), Some("9.2")).unwrap();
        let losing = MigrationPair {
            replaced: vec!["spec.x".into()],
            older_data: None,
            ..back("emptied")
        };
        let pairs = with_older_data(vec![losing], [back("emptied"), back("kept")]);
        let names: Vec<&str> = pairs.iter().map(|p| p.target.name.as_str()).collect();
        assert_eq!(names, ["emptied", "kept"]);
        assert!(pairs[0].older_data.is_none());
        assert!(pairs[1].older_data.is_some());
    }

    #[allow(clippy::too_many_arguments)]
    fn stamped(
        kind: &str,
        ns: &str,
        name: &str,
        pkg_ns: &str,
        pkg: &str,
        lifecycle: Option<&str>,
        storage_class: Option<&str>,
        size: Option<&str>,
        identity_hash: &str,
    ) -> Value {
        let mut anns = serde_json::Map::new();
        anns.insert(keys::PACKAGE.into(), json!(pkg));
        anns.insert(keys::PACKAGE_NAMESPACE.into(), json!(pkg_ns));
        anns.insert(keys::IDENTITY_HASH.into(), json!(identity_hash));
        if let Some(lc) = lifecycle {
            anns.insert(keys::LIFECYCLE.into(), json!(lc));
        }

        let mut spec = serde_json::Map::new();
        if let Some(sc) = storage_class {
            spec.insert("storageClassName".into(), json!(sc));
        }
        if let Some(s) = size {
            spec.insert("resources".into(), json!({ "requests": { "storage": s } }));
        }

        json!({
            "apiVersion": "v1",
            "kind": kind,
            "metadata": {
                "name": name,
                "namespace": ns,
                "annotations": anns,
            },
            "spec": spec,
        })
    }

    /// Return `manifest` with its `apiVersion` set.
    fn with_api(mut manifest: Value, api_version: &str) -> Value {
        manifest["apiVersion"] = json!(api_version);
        manifest
    }

    #[test]
    fn detects_storage_class_swap() {
        // Same slot (immich/storage), same kind, different PVC name and
        // storageClass, representing a storage backend migration.
        let old = vec![stamped(
            "PersistentVolumeClaim",
            "immich",
            "storage-old",
            "immich",
            "storage",
            Some("stateful"),
            Some("local-path"),
            Some("100Gi"),
            "aaaa",
        )];
        let new = vec![stamped(
            "PersistentVolumeClaim",
            "immich",
            "storage-new",
            "immich",
            "storage",
            Some("stateful"),
            Some("zfs-tank"),
            Some("200Gi"),
            "bbbb",
        )];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert_eq!(pairs.len(), 1);
        assert_eq!(pairs[0].slot, "immich/storage");
        assert!(pairs[0].reason.contains("storageClass"));
    }

    /// Return `manifest` with `spec.<key>` set to `value`.
    fn with_spec(mut manifest: Value, key: &str, value: Value) -> Value {
        manifest["spec"][key] = value;
        manifest
    }

    /// Return `manifest` marked as an import marker.
    fn as_import_marker(mut manifest: Value) -> Value {
        manifest["metadata"]["annotations"][keys::MODE] = json!("import");
        manifest["apiVersion"] = json!(keys::API_VERSION);
        manifest
    }

    /// Return a manifest of `kind` and `name` in the stateful package `data/postgres`.
    fn in_postgres(kind: &str, name: &str, identity_hash: &str) -> Value {
        stamped(
            kind,
            "data",
            name,
            "data",
            "postgres",
            Some("stateful"),
            None,
            None,
            identity_hash,
        )
    }

    #[test]
    fn detects_statefulset_to_operator_resource() {
        // Moving a database from a StatefulSet to an operator's custom
        // resource pairs across kinds, because both declare storage.
        let old = vec![with_spec(
            with_api(in_postgres("StatefulSet", "postgres", "aaaa"), "apps/v1"),
            "volumeClaimTemplates",
            json!([{ "metadata": { "name": "data" } }]),
        )];
        let new = vec![with_spec(
            with_api(
                in_postgres("Cluster", "postgres", "bbbb"),
                "postgresql.cnpg.io/v1",
            ),
            "storage",
            json!({ "size": "10Gi" }),
        )];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert_eq!(pairs.len(), 1);
        assert_eq!(pairs[0].reason, "StatefulSet removed, Cluster added");
    }

    #[test]
    fn detects_operator_swap_cross_kind() {
        // Kix cannot see where a custom resource keeps its data, so a swap
        // between two operators' resources pairs.
        let old = vec![with_api(
            in_postgres("SGCluster", "postgres", "aaaa"),
            "stackgres.io/v1",
        )];
        let new = vec![with_api(
            in_postgres("Cluster", "postgres", "bbbb"),
            "postgresql.cnpg.io/v1",
        )];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert_eq!(pairs.len(), 1);
        assert_eq!(pairs[0].reason, "SGCluster removed, Cluster added");
    }

    #[test]
    fn ignores_builtin_without_storage_to_custom_resource() {
        // A ConfigMap holds no data, so replacing it with a custom resource
        // moves none.
        let old = vec![in_postgres("ConfigMap", "postgres", "aaaa")];
        let new = vec![with_api(
            in_postgres("Cluster", "postgres", "bbbb"),
            "postgresql.cnpg.io/v1",
        )];
        assert!(detect_migration_pairs(&new, &old, &Instances::default()).is_empty());
    }

    #[test]
    fn detects_persistent_volume_to_custom_resource() {
        // A PersistentVolume declares its size in `spec.capacity.storage`.
        let old = vec![with_spec(
            in_postgres("PersistentVolume", "postgres-data", "aaaa"),
            "capacity",
            json!({ "storage": "10Gi" }),
        )];
        let new = vec![with_api(
            in_postgres("Cluster", "postgres", "bbbb"),
            "postgresql.cnpg.io/v1",
        )];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert_eq!(pairs.len(), 1);
        assert_eq!(pairs[0].reason, "PersistentVolume removed, Cluster added");
    }

    /// Return a StatefulSet named `name` in `data/postgres` with a volume
    /// claim template.
    fn postgres_statefulset(name: &str, identity_hash: &str) -> Value {
        with_spec(
            with_api(in_postgres("StatefulSet", name, identity_hash), "apps/v1"),
            "volumeClaimTemplates",
            json!([{ "metadata": { "name": "data" } }]),
        )
    }

    #[test]
    fn detects_same_kind_rename() {
        let old = vec![postgres_statefulset("postgres", "aaaa")];
        let new = vec![postgres_statefulset("postgres-v2", "bbbb")];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert_eq!(pairs.len(), 1);
        assert_eq!(pairs[0].target.name, "postgres-v2");
    }

    #[test]
    fn prefers_a_candidate_of_the_same_kind() {
        let old = vec![postgres_statefulset("postgres", "aaaa")];
        let new = vec![
            with_api(
                in_postgres("Cluster", "postgres", "bbbb"),
                "postgresql.cnpg.io/v1",
            ),
            postgres_statefulset("postgres-v2", "cccc"),
        ];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert_eq!(pairs.len(), 1);
        assert_eq!(pairs[0].target.name, "postgres-v2");
    }

    #[test]
    fn ignores_same_kind_rename_of_objects_without_data() {
        // Renaming an object that holds no data moves no data, even in a
        // stateful package. The StatefulSet has no volume claim template.
        for (kind, api) in [
            ("Job", "batch/v1"),
            ("ConfigMap", "v1"),
            ("Secret", "v1"),
            ("NetworkPolicy", "networking.k8s.io/v1"),
            ("StatefulSet", "apps/v1"),
        ] {
            let old = vec![with_api(in_postgres(kind, "postgres", "aaaa"), api)];
            let new = vec![with_api(in_postgres(kind, "postgres-v2", "bbbb"), api)];
            assert!(
                detect_migration_pairs(&new, &old, &Instances::default()).is_empty(),
                "{kind}"
            );
        }
    }

    /// The first deploy of a build that names the bootstrap Job
    /// `<instance>-<namespace>-bootstrap` removes the Job named after its
    /// content hash. That rename moves no data, while a renamed claim in
    /// the same deploy still pairs.
    #[test]
    fn bootstrap_job_rename_is_not_a_migration_but_a_claim_rename_is() {
        let claim = |name: &str, hash: &str| {
            marked(
                with_spec(
                    in_postgres("PersistentVolumeClaim", name, hash),
                    "resources",
                    json!({ "requests": { "storage": "10Gi" } }),
                ),
                "true",
            )
        };
        let job = |name: &str, hash: &str| with_api(in_postgres("Job", name, hash), "batch/v1");
        let old = vec![
            job("postgres-bootstrap-1a2b3c4d", "aaaa"),
            claim("data-old", "bbbb"),
        ];
        let new = vec![
            job("postgres-data-bootstrap", "cccc"),
            claim("data-new", "dddd"),
        ];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert_eq!(pairs.len(), 1, "{pairs:?}");
        assert_eq!(pairs[0].source.name, "data-old");
        assert_eq!(pairs[0].target.name, "data-new");
    }

    #[test]
    fn ignores_removed_import_marker() {
        // A stateful package stops importing a Secret and adds a
        // PodDisruptionBudget. Neither holds data.
        let old = vec![as_import_marker(in_postgres(
            "PackageInstance",
            "secret-ref-password",
            "aaaa",
        ))];
        let new = vec![with_api(
            in_postgres("PodDisruptionBudget", "postgres", "bbbb"),
            "policy/v1",
        )];
        assert!(detect_migration_pairs(&new, &old, &Instances::default()).is_empty());
    }

    #[test]
    fn ignores_added_import_marker() {
        // An import marker never pairs, even with a removed object of its kind.
        let old = vec![in_postgres("PackageInstance", "postgres", "aaaa")];
        let new = vec![as_import_marker(in_postgres(
            "PackageInstance",
            "secret-ref-password",
            "bbbb",
        ))];
        assert!(detect_migration_pairs(&new, &old, &Instances::default()).is_empty());
    }

    #[test]
    fn ignores_cross_kind_without_storage() {
        // A Deployment replaced by a ConfigMap in a stateful package moves no data.
        let old = vec![with_api(
            in_postgres("Deployment", "postgres", "aaaa"),
            "apps/v1",
        )];
        let new = vec![in_postgres("ConfigMap", "postgres", "bbbb")];
        assert!(detect_migration_pairs(&new, &old, &Instances::default()).is_empty());
    }

    #[test]
    fn ignores_cross_kind_when_only_the_source_holds_data() {
        // A removed claim does not pair with an added object that declares no storage.
        let old = vec![stamped(
            "PersistentVolumeClaim",
            "data",
            "postgres",
            "data",
            "postgres",
            Some("stateful"),
            None,
            Some("10Gi"),
            "aaaa",
        )];
        let new = vec![in_postgres("Service", "postgres", "bbbb")];
        assert!(detect_migration_pairs(&new, &old, &Instances::default()).is_empty());
    }

    #[test]
    fn ignores_same_k8s_identity_patch() {
        // An unchanged identity (`kind/ns/name`) with modified content is an
        // in-place patch, so data stays in place.
        let old = vec![stamped(
            "PersistentVolumeClaim",
            "immich",
            "storage",
            "immich",
            "storage",
            Some("stateful"),
            Some("local-path"),
            Some("100Gi"),
            "aaaa",
        )];
        let new = vec![stamped(
            "PersistentVolumeClaim",
            "immich",
            "storage",
            "immich",
            "storage",
            Some("stateful"),
            Some("local-path"),
            Some("200Gi"),
            "bbbb",
        )];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert!(pairs.is_empty());
    }

    #[test]
    fn ignores_ephemeral_lifecycle() {
        // Ephemeral resources do not form migration pairs.
        let old = vec![stamped(
            "PersistentVolumeClaim",
            "monitoring",
            "loki-old",
            "monitoring",
            "loki",
            Some("ephemeral"),
            Some("local-path"),
            Some("5Gi"),
            "aaaa",
        )];
        let new = vec![stamped(
            "PersistentVolumeClaim",
            "monitoring",
            "loki-new",
            "monitoring",
            "loki",
            Some("ephemeral"),
            Some("zfs-tank"),
            Some("5Gi"),
            "bbbb",
        )];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert!(pairs.is_empty());
    }

    #[test]
    fn ignores_l7_swap_ingress_to_httproute() {
        // Two non-stateful resources in the same slot do not form a pair.
        let old = vec![stamped(
            "Ingress", "immich", "immich", "immich", "immich", None, None, None, "aaaa",
        )];
        let new = vec![stamped(
            "HTTPRoute",
            "immich",
            "immich",
            "immich",
            "immich",
            None,
            None,
            None,
            "bbbb",
        )];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert!(pairs.is_empty());
    }

    #[test]
    fn orphan_stateful_without_replacement_is_not_a_pair() {
        // A removed PVC without a replacement is an orphan.
        let old = vec![stamped(
            "PersistentVolumeClaim",
            "immich",
            "storage",
            "immich",
            "storage",
            Some("stateful"),
            Some("local-path"),
            Some("100Gi"),
            "aaaa",
        )];
        let new: Vec<Value> = vec![];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert!(pairs.is_empty());
    }

    #[test]
    fn matches_multiple_pairs_in_one_diff() {
        // Multiple storage slots can migrate in one plan.
        let old = vec![
            stamped(
                "PersistentVolumeClaim",
                "immich",
                "storage-old",
                "immich",
                "storage",
                Some("stateful"),
                Some("local-path"),
                Some("100Gi"),
                "aaaa",
            ),
            stamped(
                "PersistentVolumeClaim",
                "vaultwarden",
                "storage-old",
                "vaultwarden",
                "storage",
                Some("stateful"),
                Some("local-path"),
                Some("1Gi"),
                "cccc",
            ),
        ];
        let new = vec![
            stamped(
                "PersistentVolumeClaim",
                "immich",
                "storage-new",
                "immich",
                "storage",
                Some("stateful"),
                Some("zfs-tank"),
                Some("100Gi"),
                "bbbb",
            ),
            stamped(
                "PersistentVolumeClaim",
                "vaultwarden",
                "storage-new",
                "vaultwarden",
                "storage",
                Some("stateful"),
                Some("zfs-tank"),
                Some("1Gi"),
                "dddd",
            ),
        ];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert_eq!(pairs.len(), 2);
        let slots: std::collections::HashSet<_> = pairs.iter().map(|p| p.slot.clone()).collect();
        assert!(slots.contains("immich/storage"));
        assert!(slots.contains("vaultwarden/storage"));
    }

    /// Return `manifest` with `kix.run/holds-data` set to `value`.
    fn marked(mut manifest: Value, value: &str) -> Value {
        manifest["metadata"]["annotations"][keys::HOLDS_DATA] = json!(value);
        manifest
    }

    /// The first manifest of each object decides, and an object with no
    /// manifest is one Kix did not read.
    #[test]
    fn holding_data_judges_the_first_manifest_of_each_object() {
        let pvc = json!({
            "apiVersion": "v1", "kind": "PersistentVolumeClaim",
            "metadata": {"name": "data", "namespace": "db"},
        });
        let config = json!({
            "apiVersion": "v1", "kind": "ConfigMap",
            "metadata": {"name": "settings", "namespace": "db"},
        });
        let rid = |m: &Value| ResourceId::from_value(m);
        let missing = ResourceId::new("", "Secret", "db", "gone");
        let rids = [rid(&pvc), rid(&config), missing];
        let manifests = [
            marked(pvc.clone(), "true"),
            marked(pvc.clone(), "false"),
            config,
        ];
        let held = holding_data(&rids, &manifests);
        assert_eq!(
            held,
            HashMap::from([
                (rid(&pvc), DataHeld::Yes),
                (rids[2].clone(), DataHeld::NotRead)
            ])
        );
    }

    /// A custom resource with no mark is told apart from one that says it
    /// holds data. An object with no mark that declares storage holds data,
    /// whether its kind is built in or custom.
    #[test]
    fn data_held_tells_an_unmarked_custom_resource_apart() {
        let rule = || {
            json!({
                "apiVersion": "monitoring.coreos.com/v1", "kind": "PrometheusRule",
                "metadata": {"name": "alerts", "namespace": "db"},
            })
        };
        assert_eq!(data_held(&rule()), DataHeld::NotDeclared);
        let database = json!({
            "apiVersion": "db.example.com/v1", "kind": "Database",
            "metadata": {"name": "main", "namespace": "db"},
            "spec": {"storage": {"size": "1Gi"}},
        });
        assert_eq!(data_held(&database), DataHeld::Yes);
        assert_eq!(data_held(&marked(database, "false")), DataHeld::No);
        assert_eq!(data_held(&marked(rule(), "true")), DataHeld::Yes);
        assert_eq!(data_held(&marked(rule(), "false")), DataHeld::No);
        let claim = json!({
            "apiVersion": "v1", "kind": "PersistentVolumeClaim",
            "metadata": {"name": "data", "namespace": "db"},
            "spec": {"resources": {"requests": {"storage": "1Gi"}}},
        });
        assert_eq!(data_held(&claim), DataHeld::Yes);
        let config = json!({
            "apiVersion": "v1", "kind": "ConfigMap",
            "metadata": {"name": "settings", "namespace": "db"},
        });
        assert_eq!(data_held(&config), DataHeld::No);
        assert!(may_hold_data(&rule()));
    }

    #[test]
    fn ignores_custom_resources_marked_as_holding_no_data() {
        // A PodMonitor swapped for a PrometheusRule in a stateful package
        // moves no data. Unmarked, both are custom resources and pair.
        let monitor = || {
            with_api(
                in_postgres("PodMonitor", "postgres", "aaaa"),
                "monitoring.coreos.com/v1",
            )
        };
        let rule = || {
            with_api(
                in_postgres("PrometheusRule", "postgres-alerts", "bbbb"),
                "monitoring.coreos.com/v1",
            )
        };
        assert!(
            detect_migration_pairs(
                &[marked(rule(), "false")],
                &[marked(monitor(), "false")],
                &Instances::default()
            )
            .is_empty()
        );
        assert_eq!(
            detect_migration_pairs(&[rule()], &[monitor()], &Instances::default()).len(),
            1
        );
    }

    #[test]
    fn detects_cross_kind_marked_as_holding_data() {
        let old = vec![marked(
            with_api(
                in_postgres("SGCluster", "postgres", "aaaa"),
                "stackgres.io/v1",
            ),
            "true",
        )];
        let new = vec![marked(
            with_api(
                in_postgres("Cluster", "postgres", "bbbb"),
                "postgresql.cnpg.io/v1",
            ),
            "true",
        )];
        let pairs = detect_migration_pairs(&new, &old, &Instances::default());
        assert_eq!(pairs.len(), 1);
        assert_eq!(pairs[0].reason, "SGCluster removed, Cluster added");
    }

    /// A claim's bound volume answers what its delete does to its data, by
    /// the volume's reclaim policy. Without one, the record the library
    /// made for the kind answers, and without that Kix cannot tell.
    #[test]
    fn the_outcome_of_a_delete_follows_the_volume_or_the_record() {
        let holds = Judged {
            held: DataHeld::Yes,
            loses: Some(true),
        };
        let volume = |policy: Option<&str>| ClaimVolume {
            name: "pvc-1".into(),
            reclaim_policy: policy.map(str::to_string),
        };
        let fate =
            |judged: &Judged, v: Option<&ClaimVolume>| data_outcome(judged, v).map(|o| o.fate);
        assert_eq!(
            fate(&holds, Some(&volume(Some("Delete")))),
            Some(DataFate::Deleted)
        );
        assert_eq!(
            fate(&holds, Some(&volume(Some("Retain")))),
            Some(DataFate::Kept)
        );
        assert_eq!(fate(&holds, Some(&volume(None))), None);
        assert_eq!(fate(&holds, None), Some(DataFate::Deleted));
        let keeps_claims = Judged {
            loses: Some(false),
            ..holds
        };
        assert_eq!(fate(&keeps_claims, None), Some(DataFate::Kept));
        let unrecorded = Judged {
            loses: None,
            ..holds
        };
        assert_eq!(fate(&unrecorded, None), None);
        let none = Judged {
            held: DataHeld::No,
            loses: Some(true),
        };
        assert_eq!(fate(&none, None), None);
    }

    #[test]
    fn the_mark_overrides_the_storage_shape() {
        // A custom resource marked "false" does not pair even when its spec
        // has the `storage` shape the fallback reads.
        let old = vec![marked(
            with_spec(
                with_api(
                    in_postgres("Cluster", "postgres", "aaaa"),
                    "postgresql.cnpg.io/v1",
                ),
                "storage",
                json!({ "size": "10Gi" }),
            ),
            "false",
        )];
        let new = vec![marked(
            with_api(
                in_postgres("SGCluster", "postgres", "bbbb"),
                "stackgres.io/v1",
            ),
            "true",
        )];
        assert!(detect_migration_pairs(&new, &old, &Instances::default()).is_empty());
    }

    #[test]
    fn an_unmarked_side_uses_the_fallback() {
        // The removed object was built by a Kix that wrote no mark, so its
        // custom resource kind is assumed to hold data, and it pairs with a
        // replacement marked "true".
        let old = vec![with_api(
            in_postgres("SGCluster", "postgres", "aaaa"),
            "stackgres.io/v1",
        )];
        let new = vec![marked(
            with_api(
                in_postgres("Cluster", "postgres", "bbbb"),
                "postgresql.cnpg.io/v1",
            ),
            "true",
        )];
        assert_eq!(
            detect_migration_pairs(&new, &old, &Instances::default()).len(),
            1
        );
        // An unmarked ConfigMap holds no data by its shape.
        let old = vec![in_postgres("ConfigMap", "postgres", "aaaa")];
        assert!(detect_migration_pairs(&new, &old, &Instances::default()).is_empty());
    }

    /// The CLI and the library draw the built-in boundary from the same
    /// lists. Skipped when the repository tree is not there, so a packaged
    /// crate still tests clean.
    #[test]
    fn built_in_groups_match_the_library() {
        let Some(path) = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .ancestors()
            .map(|p| p.join("kix/lib/core/api-groups.json"))
            .find(|p| p.is_file())
        else {
            return;
        };
        let lists: Value = serde_json::from_str(&std::fs::read_to_string(&path).unwrap()).unwrap();
        let strings = |key: &str| -> Vec<String> {
            lists[key]
                .as_array()
                .unwrap_or_else(|| panic!("{} has no {key} list", path.display()))
                .iter()
                .map(|v| v.as_str().unwrap().to_string())
                .collect()
        };
        assert_eq!(strings("builtinGroups"), types::BUILTIN_GROUPS);
        assert_eq!(strings("knownCrdGroups"), types::KNOWN_CRD_GROUPS);
    }
}
