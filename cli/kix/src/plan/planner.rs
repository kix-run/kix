//! The plan of a deploy: everything it decides before it writes.
//!
//! [`Planner::run`] runs the steps `kix plan` and `kix deploy` share, so a
//! plan made with a deploy's flags is that deploy's plan:
//!
//! 1. the baseline: the closures the build is compared with (see
//!    [`super::baseline`]);
//! 2. the changes: for a Kix cluster read from revisions, what the one
//!    planner decides from the live objects and the cluster's records
//!    ([`super::decide`]); for any other, the build against the Active
//!    closure, with what failed and kept deploys left folded in;
//! 3. the plan: the engine plan, the package diff people review, and the
//!    check that refuses a write or delete the diff does not show
//!    ([`super::objects::of`]).
//!
//! A rollback runs [`Planner::rollback`], the last two steps, over the
//! baseline of the record it returns to ([`Baseline::of_record`]), and gets
//! the same [`Planned`] a deploy does. The planner prints
//! nothing: it reports what it finds through a [`PlanEvent`] callback.
//!
//! [`Planned`] is plain data: the build, its manifests, the baseline, and the
//! [`CheckedPlan`]. A [`CheckedPlan`] comes only from the check, its fields
//! are private, and after the check it changes only by the
//! `--record-annotation` values on the record ([`Planned::annotate_record`]),
//! the apiserver's answers in the package diff ([`Planned::overlay`]), and
//! orphans dropped from the prune ([`CheckedPlan::keep_shared`]).
//! [`CheckedPlan::dry_run`] runs the engine over it with every write sent as
//! a dry run, and [`CheckedPlan::run`] runs it for real, with the prune
//! policy, conflict handling, and Activation record the check used.
//!
//! The engine, `cluster::scheduler::run_deploy`, is private to the library.
//! The only other way to reach it is the operator's [`super::live::LivePlan`],
//! which plans from a sweep of the live objects it makes itself without
//! holding the plan to a package diff.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;

use kube::client::Client;
use kube::discovery::{ApiResource, Scope};
use serde_json::Value;

use crate::manifest::kinds::{self, GroupKind};

use super::baseline::Baseline;
use super::data_versions::Before;
use super::decide::{self, Label, Ledger};
use super::document::{
    DriftChange, LeftAlone, LiveValueKept, Objects, PlanFlags, WriteChange, WriteReason,
};
use super::objects;
use super::origin::{FoldedBy, value_at};
use super::server::Overlay;
use super::{PackageDiff, PlanError, PlanEvent, UnknownInstances, diff_sent};
use crate::build_source::InstallableBuild;
use crate::build_source::SopsSources;
use crate::cluster::activation::{KeptOrphans, OpenedRecords, Record, Records, features};
use crate::cluster::apply::ChangeAction;
use crate::cluster::binding::{self, BindingError};
use crate::cluster::discovery::{self, Discovery};
use crate::cluster::edges::Prior;
use crate::cluster::errors;
use crate::cluster::errors::FetchError;
use crate::cluster::graph::DeleteOrder;
use crate::cluster::graph::ResourceGraph;
use crate::cluster::head::{self, HeadRead, Lock};
use crate::cluster::inventory;
use crate::cluster::inventory::SharedOrphan;
use crate::cluster::inventory::{Live, LiveObjects};
use crate::cluster::kubernetes_version::{self, VersionError};
use crate::cluster::migrate::{
    DataHeld, MigrationPair, builds_going_back, detect_migration_pairs, replaces_losing_data,
    with_older_data,
};
use crate::cluster::ops::Removes;
use crate::cluster::ops::ResourceIo;
use crate::cluster::ops::{
    Cluster, DryRun, Force, KubeResources, RecordConfig, kept_orphans_revision,
};
use crate::cluster::owned_view::{LIVE_VALUE_NOT_SHOWN, hide_unbuilt};
use crate::cluster::platform_grant::{self, ConsumerBuild, GrantError};
use crate::cluster::preview::{DryRunAnswer, DryRunOutcome, PruneAnswer};
use crate::cluster::revision::RevisionSet;
use crate::cluster::scheduler::{
    self, DeployError, DeployPlan, Ending, LastRuns, PrunePolicy, SchedulerConfig,
};
use crate::cluster::session::LazySession;
use crate::cluster::stream::{DeployObserver, DeployResult, NodeId};
use crate::eval::store_graph::{KixPackageIndex, KubernetesBinding, StoreGraph};
use crate::manifest::lifecycle::KeptWhenRemoved;
use crate::manifest::types::ResourceId;
use crate::manifest::{keys, lifecycle};

/// What [`Planner::run`] compares the new build with.
#[derive(Debug, Clone)]
pub enum OldSide {
    /// The build the local activation cache names, without connecting
    /// (`--offline`). The plan then cannot see failed records or
    /// orphans earlier deploys kept.
    LocalCache,
    /// The cluster's records, read through the command's session.
    Cluster(LazySession),
}

/// What a build changes on a cluster, before any of it is checked.
struct Changes {
    /// One per object of the build and per orphan.
    actions: Vec<ChangeAction>,
    /// The objects the build drops.
    orphans: Vec<ResourceId>,
    /// What the run's kept-orphans revision names besides the orphans the
    /// run leaves on the cluster.
    kept_orphans: KeptOrphans,
    /// The objects the run applies with force, the ones that revert drift.
    force: HashSet<ResourceId>,
    /// Why the run writes each object whose write the new build alone does
    /// not explain.
    reasons: HashMap<ResourceId, WriteReason>,
    /// The `Failed` and `Partial` records whose leftovers the plan takes
    /// in, or `None` when the plan compared builds and folded in the ones
    /// the baseline resolved.
    consumed: Option<Vec<String>>,
    /// The live objects of the orphans, as manifests, which order the prune
    /// and describe the kept orphans when no build on this machine has them.
    orphan_manifests: Vec<Value>,
    /// The objects that need the migration write.
    migrations: Migrations,
    /// The orphans that need the migration write. The run writes it to the
    /// ones it keeps.
    orphan_migrations: Vec<ResourceId>,
    /// The objects the run takes over ([`decide::Adopted`]), or `None` when
    /// the plan did not read the cluster.
    adopts: Option<Vec<decide::Adopted>>,
    /// The objects whose data the run takes back to an older version.
    older_data: Vec<MigrationPair>,
}

/// Where a plan runs: a connection to the cluster, its discovery read
/// through that connection, and the SOPS sources of this machine or the
/// build. Made only by [`Target::connect`], so the run's records are opened
/// from what that cluster serves.
pub struct Target {
    client: Client,
    discovery: Discovery,
    sops: SopsSources,
}

impl Target {
    /// Discover what the cluster behind `client` serves. A group version
    /// whose API does not answer stops the plan only when the build, or an
    /// object the plan must judge, has a kind it may serve
    /// ([`Discovery::require_kinds_of`]).
    pub async fn connect(client: Client, sops: SopsSources) -> Result<Target, FetchError> {
        let discovery = discovery::discover_available(&client).await?;
        Ok(Target {
            client,
            discovery,
            sops,
        })
    }

    pub fn client(&self) -> &Client {
        &self.client
    }

    /// Return the API resources discovered when the target connected. The run
    /// refreshes discovery after CRDs land.
    pub fn discovery(&self) -> &[(ApiResource, Scope)] {
        &self.discovery
    }
}

/// The engine plan, the package diff people review, and the objects the
/// one writes and deletes as the other shows them. Made only by
/// [`Planner::plan`] and [`Planner::run`], after the check.
/// [`CheckedPlan::keep_shared`] later narrows the prune and the package
/// diff but leaves `objects` as reviewed, so it may list deletes that
/// will not run, never fewer.
pub struct CheckedPlan {
    flags: PlanFlags,
    plan: DeployPlan,
    /// The hashes of the new build's objects, which the run's conversion of
    /// an older Kix's records reads.
    build_hashes: crate::cluster::revision::convert::BuildHashes,
    orphans: Vec<ResourceId>,
    /// The orphans that are import markers ([`import_markers`]), judged by
    /// their live objects where the plan read them.
    orphan_markers: HashSet<ResourceId>,
    shared_orphans: Vec<SharedOrphan>,
    kept_orphans: KeptOrphans,
    pkg_diff: PackageDiff,
    objects: Objects,
    activation_name: Option<String>,
    activation_identity_hash: Option<String>,
    /// The Activation record's manifest, which the run creates before the
    /// first node. The plan applies the same manifest as its last node.
    record: Option<Value>,
    /// Failed records whose leftovers the plan folded in. Superseded when
    /// the run finalizes.
    consumed_failed: Vec<String>,
    /// Whether the cluster's current record already names this build, so a
    /// run that changes no object has no record to write. A plan made with
    /// `--only` never makes its record current, so it counts as named.
    record_current: bool,
    /// Whether the last deploy of the current record's build ended well
    /// ([`Record::ended_well`]). A plan made with `--only` counts as if it
    /// did, because it checks only its own part.
    ended_well: bool,
    /// The Kix cluster the check found its records and shared orphans by.
    /// The run finalizes its record and prunes under it.
    cluster: String,
    /// The baseline's manifests ([`Baseline::manifests`]) and the edges
    /// between them, which order the prune and fill the run's kept-orphans
    /// revision. A plan that read the cluster takes the edges from this Kix
    /// cluster's revisions ([`Ledger::edges`]), because some manifests may
    /// be live objects. A plan made with `--offline` read only builds, and
    /// takes them from their annotations.
    prior: Prior,
    /// The new build's revisions, which the run's record names. A plan
    /// made with `--only` names every instance of the build too.
    revisions: RevisionSet,
    /// What the checks a run makes when it connects after the plan
    /// (`--offline`) read from the new build.
    target_checks: TargetChecks,
    /// What a plan made with `--only` leaves for a later deploy, or `None`
    /// for a plan of the whole build.
    left_alone: Option<LeftAlone>,
    /// The instances that the instances `--only` names need, which a plan
    /// made with `--only` applies in full too. Empty otherwise.
    needed: Vec<String>,
    /// The objects the plan labels as reverting drift, each with what the
    /// API server answered its forced apply would take
    /// ([`CheckedPlan::ask_takes_back`]), or `None` until it was asked or
    /// when the answer is not known. The run applies an object with force
    /// only while the server gives that same answer, and an object without
    /// one without force.
    force: HashMap<ResourceId, Option<Vec<crate::cluster::drift::TakenField>>>,
    /// The migration writes the run makes.
    migrations: Migrations,
    /// A run of the plan first gives records an older Kix wrote revisions
    /// ([`crate::cluster::revision::convert`]).
    converts: bool,
    /// The objects the run takes over, sorted, or `None` when the plan did
    /// not read the cluster.
    adopts: Option<Vec<super::document::Adoption>>,
    /// The objects whose data the run takes back to an older version.
    older_data: Vec<MigrationPair>,
}

/// What [`CheckedPlan::run`] passes to the engine about the migration write.
pub(crate) use crate::cluster::ops::Migrations;

/// What a run of a [`CheckedPlan`] would do ([`CheckedPlan::work`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Work {
    /// It writes nothing, prunes nothing, and no Job's last run failed.
    Nothing,
    /// It writes and prunes nothing, but it reports Jobs whose last run
    /// failed, or reads Jobs the plan could not read.
    JobsOnly,
    /// It changes no object, but the run checks the whole build and makes
    /// its record current ([`CheckedPlan::unproven`] says why). The objects
    /// on the cluster already match the build, as after a failed deploy that
    /// applied everything.
    RecordOnly,
    /// It writes or prunes.
    Changes,
}

/// Why a run checks the whole build although it writes no object
/// ([`CheckedPlan::unproven`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unproven {
    /// The cluster's current record does not name this build.
    NotActive,
    /// It does, but the last deploy of the build failed, was stopped, or
    /// deployed only a part of it.
    Unfinished,
}

/// What a deploy of a [`CheckedPlan`] does ([`CheckedPlan::start`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Start {
    /// It writes nothing. `unchanged` counts the plan's nodes, which a run
    /// would have reported unchanged.
    Nothing { unchanged: usize },
    /// It starts no run, and only marks Superseded the failed records the
    /// plan folded in ([`CheckedPlan::supersede_failed`]). `unchanged` is as
    /// for [`Start::Nothing`].
    Supersede { unchanged: usize },
    /// It runs the plan.
    Run,
}

/// Mark the Activation records named in `names` Superseded, and return how
/// many were marked.
async fn supersede(client: &Client, names: &[String]) -> usize {
    if names.is_empty() {
        return 0;
    }
    let Ok(discovery) = discovery::discover_available(client).await else {
        return 0;
    };
    let Some(records) = Records::open(client, &discovery)
        .ok()
        .and_then(OpenedRecords::into_records)
    else {
        return 0;
    };
    let mut done = 0;
    for name in names {
        match records.supersede(name).await {
            Ok(()) => done += 1,
            Err(e) => tracing::warn!(activation = %name, error = %e, "could not supersede"),
        }
    }
    done
}

/// Why a build may not go to a Kubernetes cluster.
#[derive(Debug, thiserror::Error)]
pub enum TargetError {
    /// The build is bound to another Kubernetes cluster, names none while
    /// this one accepts only builds that name it, or would deploy a cluster
    /// that Kix 0.6 named `cluster` under a new name.
    #[error("{0}")]
    Binding(Box<BindingError>),
    /// The build was checked against a Kubernetes version this cluster
    /// does not run.
    #[error("{0}")]
    KubernetesVersion(Box<VersionError>),
    /// The build is a consumer's, and deploys what its platform does not
    /// grant it now.
    #[error("{0}")]
    Grant(Box<GrantError>),
}

impl TargetError {
    /// Return `true` when the check could not run, so that a later try may
    /// pass with the same build.
    pub fn is_unread(&self) -> bool {
        match self {
            TargetError::Binding(e) => e.is_unread(),
            TargetError::KubernetesVersion(e) => !e.is_mismatch(),
            TargetError::Grant(e) => e.is_unread(),
        }
    }

    /// Return the reason of the event the operator publishes.
    pub fn event_reason(&self) -> &'static str {
        match (self, self.is_unread()) {
            (TargetError::Binding(_), false) => "BindingRefused",
            (TargetError::Binding(_), true) => "BindingUnchecked",
            (TargetError::KubernetesVersion(_), false) => "KubernetesVersionRefused",
            (TargetError::KubernetesVersion(_), true) => "KubernetesVersionUnchecked",
            (TargetError::Grant(_), false) => "PlatformGrantRefused",
            (TargetError::Grant(_), true) => "PlatformGrantUnchecked",
        }
    }
}

/// Refuse to deploy `build` to the Kubernetes
/// cluster behind `client` when it belongs to another one
/// ([`binding::check`]), when it would deploy a cluster that Kix 0.6 named
/// `cluster` under a new name ([`binding::check_name`]), or when it was
/// checked against a Kubernetes version that cluster does not run
/// ([`kubernetes_version::check`]). The commands and the operator both run
/// this list, so a check added here holds for both.
pub async fn check_target(
    client: &Client,
    connection: &binding::Connection,
    build: &BuildIdentity,
) -> Result<(), TargetError> {
    let BuildIdentity {
        cluster,
        name_from_flake_key,
        kubernetes,
    } = build;
    binding::check(
        client,
        connection,
        binding::Action::Deploy,
        cluster,
        kubernetes.uid.as_deref(),
    )
    .await
    .map_err(|e| TargetError::Binding(Box::new(e)))?;
    binding::check_name(client, connection, cluster, *name_from_flake_key)
        .await
        .map_err(|e| TargetError::Binding(Box::new(e)))?;
    kubernetes_version::check(
        client,
        connection,
        cluster,
        kubernetes.version.as_deref(),
        kubernetes.version_from.as_deref(),
    )
    .await
    .map_err(|e| TargetError::KubernetesVersion(Box::new(e)))
}

/// Refuse a build of `cluster` that is outside what its platform grants it, or
/// that drops the platform ([`platform_grant::check`]). Return the grant that
/// could not be checked, if any. `consumer` is `None` for a build that is no
/// consumer's.
pub async fn check_grant(
    client: &Client,
    cluster: &str,
    consumer: Option<&ConsumerBuild>,
) -> Result<Option<platform_grant::Unchecked>, TargetError> {
    platform_grant::check(client, cluster, consumer)
        .await
        .map_err(|e| TargetError::Grant(Box::new(e)))
}

/// What [`check_target`] reads of a build.
#[derive(Debug, Clone)]
pub struct BuildIdentity {
    pub cluster: String,
    pub name_from_flake_key: bool,
    pub kubernetes: KubernetesBinding,
}

impl From<&KixPackageIndex> for BuildIdentity {
    fn from(index: &KixPackageIndex) -> Self {
        BuildIdentity {
            cluster: index.cluster.clone(),
            name_from_flake_key: index.name_from_flake_key,
            kubernetes: index.kubernetes.clone(),
        }
    }
}

/// What the checks a command makes when it connects read from the new
/// build ([`check_target`] and [`check_grant`]).
#[derive(Debug, Clone)]
pub struct TargetChecks {
    identity: BuildIdentity,
    consumer: Option<ConsumerBuild>,
}

impl TargetChecks {
    /// Return the checks for the build `graph`.
    pub fn of(graph: &StoreGraph) -> Self {
        TargetChecks {
            identity: BuildIdentity {
                cluster: graph.cluster_name.clone(),
                name_from_flake_key: graph.name_from_flake_key,
                kubernetes: KubernetesBinding {
                    uid: graph.kubernetes_uid.clone(),
                    version: graph.kubernetes_version.clone(),
                    version_from: graph.kubernetes_version_from.clone(),
                },
            },
            consumer: ConsumerBuild::of(graph),
        }
    }

    /// Run every check against the Kubernetes cluster behind `client`. Pass
    /// `report` the event for a grant that could not be checked.
    pub async fn run(
        &self,
        client: &Client,
        connection: &binding::Connection,
        report: &dyn Fn(PlanEvent<'_>),
    ) -> Result<(), PlanError> {
        check_target(client, connection, &self.identity).await?;
        let unchecked = check_grant(client, &self.identity.cluster, self.consumer.as_ref()).await?;
        if let Some(unchecked) = &unchecked {
            report(PlanEvent::GrantUnchecked(unchecked));
        }
        Ok(())
    }
}

impl CheckedPlan {
    /// Return the objects a run of the plan takes over, sorted, or `None`
    /// when the plan did not read the cluster.
    pub fn adopts(&self) -> Option<&[super::document::Adoption]> {
        self.adopts.as_deref()
    }

    /// Return the objects whose data the run takes back to an older version
    /// ([`crate::cluster::migrate::goes_back`]).
    pub fn older_data(&self) -> &[MigrationPair] {
        &self.older_data
    }

    /// Return the flags that the plan was made and checked with.
    pub fn flags(&self) -> &PlanFlags {
        &self.flags
    }

    /// Return the Kix cluster the plan was checked for.
    pub fn cluster(&self) -> &str {
        &self.cluster
    }

    /// Return what a plan made with `--only` leaves for a later deploy of
    /// the whole build, or `None` for a plan of the whole build.
    pub fn left_alone(&self) -> Option<LeftAlone> {
        self.left_alone
    }

    /// Return the instances that a plan made with `--only` applies in full
    /// because the named ones need them, sorted.
    pub fn needed(&self) -> &[String] {
        &self.needed
    }

    /// Return every instance a plan made with `--only` applies in full: the
    /// named ones and the ones they need, sorted.
    pub fn applied_instances(&self) -> Vec<String> {
        let mut all: Vec<String> = self
            .flags
            .only
            .iter()
            .chain(&self.needed)
            .cloned()
            .collect();
        all.sort();
        all.dedup();
        all
    }

    /// Return how a run of the plan ends once every node has a verdict.
    fn ending(&self) -> Ending {
        if !self.flags.only.is_empty() {
            Ending::Partial
        } else if self.flags.prune_first {
            Ending::PruneFirst
        } else {
            Ending::Finalize(self.flags.prune)
        }
    }

    pub fn plan(&self) -> &DeployPlan {
        &self.plan
    }

    /// Return which applies of a run take ownership of fields another field
    /// manager owns: every apply under `--force-conflicts`, else the applies
    /// of the objects the plan labels as reverting drift for which the API
    /// server said what the forced apply takes ([`CheckedPlan::ask_takes_back`]).
    pub(crate) fn force(&self) -> Force {
        let asked: HashMap<ResourceId, Vec<crate::cluster::drift::TakenField>> = self
            .force
            .iter()
            .filter_map(|(rid, taken)| Some((rid.clone(), taken.clone()?)))
            .collect();
        if self.flags.force_conflicts {
            Force::All
        } else if asked.is_empty() {
            Force::None
        } else {
            Force::Only(asked)
        }
    }

    /// Ask the API server behind `target`, for each object the plan labels as
    /// reverting drift, what its forced apply would take from other field
    /// managers ([`crate::cluster::apply::takes_back`]), and keep the answer
    /// for the run. The run applies an object with force only while the
    /// server gives it the same answer.
    ///
    /// Each object is asked with the manifest the run sends: its SOPS values
    /// decrypted from `target`'s sources, without each ceded field another
    /// manager holds, and under the name that owns Kix's fields when the
    /// run applies it. An object whose answer is not known keeps no answer,
    /// so the run applies it without force and Kubernetes refuses a conflict.
    /// [`CheckedPlan::dry_run`] calls this. A plan that was never asked
    /// applies every object without force, as a deploy with `--offline` does.
    pub async fn ask_takes_back(&mut self, target: &Target) {
        use crate::cluster::ops::SecretHydrator as _;
        let hydrator = crate::cluster::ops::SopsHydrator::new(target.sops.clone());
        let manifests: HashMap<ResourceId, Value> = self
            .plan
            .nodes()
            .iter()
            .filter_map(|n| match &n.id {
                NodeId::Resource(rid) if self.force.contains_key(rid) => {
                    Some((rid.clone(), n.action.written()?.clone()))
                }
                _ => None,
            })
            .collect();
        for (rid, taken) in &mut self.force {
            *taken = None;
            let Some(manifest) = manifests.get(rid) else {
                continue;
            };
            let Ok((manifest, _)) = hydrator.hydrate(manifest.clone()).await else {
                continue;
            };
            let Some((ar, scope)) = discovery::find(&target.discovery, &rid.group, &rid.kind)
            else {
                continue;
            };
            let manager = if self.migrations.renamed.contains(rid) {
                crate::cluster::field_manager::FieldManager::legacy_for(&self.cluster)
            } else {
                crate::cluster::field_manager::FieldManager::of(&self.cluster)
            };
            let api = discovery::api_for(&target.client, ar, scope, rid);
            *taken = ask(&api, rid, &manager, &manifest).await;
        }
    }

    /// Return the objects whose package set `whenRemoved = "keep"` on them,
    /// which no prune deletes.
    pub fn keep(&self) -> &KeptWhenRemoved {
        &self.prior.keep
    }

    /// Return the orphans that this cluster's prune may delete. Orphans that
    /// another Kix cluster still deploys are in [`CheckedPlan::shared_orphans`].
    pub fn orphans(&self) -> &[ResourceId] {
        &self.orphans
    }

    pub fn shared_orphans(&self) -> &[SharedOrphan] {
        &self.shared_orphans
    }

    /// Return each CustomResourceDefinition that the build no longer
    /// declares, by name, with the orphan that declared it: the definition
    /// itself, or else a reference to it (`scope.mkCRDRef`). A definition
    /// that an object staying in the build, or an object the new build adds,
    /// still declares is not listed.
    pub fn kinds_leaving(&self) -> Vec<(ResourceId, String)> {
        let added = self.plan.nodes().iter().filter_map(|n| n.action.written());
        kinds_leaving(&self.prior.manifests, &self.orphans, added)
    }

    /// Return the orphans that are import markers ([`import_markers`]).
    pub fn orphan_markers(&self) -> &HashSet<ResourceId> {
        &self.orphan_markers
    }

    /// Return the orphans that hold data or may hold data, judged by
    /// [`crate::cluster::migrate::data_held`] on their manifest in an
    /// earlier build, or on their live object where no build has them.
    pub fn orphans_holding_data(&self) -> HashMap<ResourceId, DataHeld> {
        crate::cluster::migrate::holding_data(&self.orphans, &self.prior.manifests)
    }

    /// Return what Kix knows about the data of each orphan
    /// ([`crate::cluster::migrate::judge_deletes`]), from the same manifests
    /// as [`CheckedPlan::orphans_holding_data`].
    pub fn orphan_data(&self) -> HashMap<ResourceId, crate::cluster::migrate::Judged> {
        crate::cluster::migrate::judge_deletes(&self.orphans, &self.prior.manifests)
    }

    /// Return the package-grouped comparison of the old side with the new build.
    pub fn pkg_diff(&self) -> &PackageDiff {
        &self.pkg_diff
    }

    /// Mark as modified each write of an unchanged file that the package
    /// diff now lists as changed. A dry run finds such a change when the
    /// live object differs from the build, as after a stopped deploy, so the
    /// write changes the object and the objects list says what the package
    /// view says.
    fn relabel_reverted_writes(&mut self) {
        let changed: HashSet<&ResourceId> = self
            .pkg_diff
            .changed
            .iter()
            .chain(&self.pkg_diff.cluster_level)
            .flat_map(|c| c.resource_diffs.iter().map(|(id, _)| id))
            .collect();
        for write in &mut self.objects.writes {
            if write.change == WriteChange::Reapplied && changed.contains(&write.resource_id()) {
                write.change = WriteChange::Modified;
            }
        }
    }

    /// Return every object the plan writes and the prune deletes; see
    /// [`super::objects`].
    pub fn objects(&self) -> &Objects {
        &self.objects
    }

    /// Return the name of the new build's Activation record.
    pub fn activation_name(&self) -> Option<&str> {
        self.activation_name.as_deref()
    }

    /// Return the identity hash of the new build's Activation record.
    pub fn activation_identity_hash(&self) -> Option<&str> {
        self.activation_identity_hash.as_deref()
    }

    /// Return the new build's `cluster.kubernetes.uid`, or `None` when its
    /// definition is not bound to one Kubernetes cluster.
    pub fn kubernetes_uid(&self) -> Option<&str> {
        self.target_checks.identity.kubernetes.uid.as_deref()
    }

    /// Return the checks a command makes when it connects to the cluster
    /// after the plan was made without connecting.
    pub fn target_checks(&self) -> &TargetChecks {
        &self.target_checks
    }

    /// Return what a run of the plan would do, given what reading its Jobs'
    /// last runs found. Only [`CheckedPlan::read_last_runs`] gives a
    /// [`LastRuns`], so this cannot be asked before the plan has read the
    /// cluster.
    pub fn work(&self, last_runs: &LastRuns) -> Work {
        if self.writes_objects()
            || !self.orphans.is_empty()
            || self.migrations.count() > 0
            || !self.migrations.releases.is_empty()
            || self.converts
        {
            return Work::Changes;
        }
        match last_runs {
            LastRuns::Read { failed } if !failed.is_empty() => Work::JobsOnly,
            LastRuns::Unreadable => Work::JobsOnly,
            LastRuns::Read { .. } if self.unproven().is_some() => Work::RecordOnly,
            LastRuns::Read { .. } => Work::Nothing,
        }
    }

    /// Return why a run of the plan checks the whole build although it
    /// writes no object, or `None` when it writes one or when the cluster's
    /// current record says that a deploy of this build ended well.
    pub fn unproven(&self) -> Option<Unproven> {
        if self.writes_objects() {
            None
        } else if !self.record_current {
            Some(Unproven::NotActive)
        } else if !self.ended_well {
            Some(Unproven::Unfinished)
        } else {
            None
        }
    }

    /// Take from `current`, the cluster's current record, whether the last
    /// deploy of its build ended well. A plan made with `--offline` learns it
    /// only once the command connects.
    pub fn note_last_deploy(&mut self, current: &Record) {
        self.ended_well = !self.flags.only.is_empty() || current.ended_well();
    }

    /// Return whether the plan writes an object of the build.
    fn writes_objects(&self) -> bool {
        self.plan
            .nodes()
            .iter()
            .any(|n| n.action.written().is_some())
    }

    /// Return whether a run of the plan checks the whole build
    /// ([`DeployPlan::checks_build`]): it writes or deletes something, or
    /// nothing says that the build's objects are ready.
    fn checks_build(&self) -> bool {
        let prunes = self.flags.prune_first || self.flags.prune == PrunePolicy::Delete;
        let deletes = prunes
            && self
                .orphans
                .iter()
                .any(|rid| self.prior.keep.never_pruned(rid).is_none());
        self.flags.only.is_empty()
            && (self.writes_objects()
                || deletes
                || self.migrations.count() > 0
                || self.converts
                || self.unproven().is_some())
    }

    /// Return whether a deploy of the plan writes to the cluster, and so
    /// takes the deploy lock and names this Kix as its writer.
    pub fn writes(&self, last_runs: &LastRuns) -> bool {
        self.start(last_runs)
            != Start::Nothing {
                unchanged: self.plan.nodes().len(),
            }
    }

    /// Decide what a deploy of the plan does, given what reading its Jobs'
    /// last runs found. Write nothing. A run that finalizes supersedes the
    /// failed records the plan folded in. With nothing to do, no run starts,
    /// so the deploy supersedes them itself. Nothing to do means the current
    /// record already names this build, so the cluster keeps one current
    /// record that matches its objects.
    pub fn start(&self, last_runs: &LastRuns) -> Start {
        let unchanged = self.plan.nodes().len();
        match self.work(last_runs) {
            Work::Nothing if self.consumed_failed.is_empty() => Start::Nothing { unchanged },
            Work::Nothing => Start::Supersede { unchanged },
            Work::JobsOnly | Work::RecordOnly | Work::Changes => Start::Run,
        }
    }

    /// Mark Superseded, through `client`, the failed records the plan folded
    /// in, for a deploy that [starts](Self::start) as [`Start::Supersede`].
    /// Return how many were marked. A record it cannot supersede is logged
    /// and folded in again by the next deploy.
    pub async fn supersede_failed(&self, client: &Client) -> usize {
        supersede(client, &self.consumed_failed).await
    }

    /// Read the last runs of the plan's Jobs on the cluster behind `client`.
    /// A Job under `kix.run/rerun` whose last run failed runs again, and an
    /// unchanged Job without it is listed in [`LastRuns::Read`]. Every
    /// command that runs a plan calls this once it has a client, before it
    /// prints the plan's reruns or decides whether to start.
    pub async fn read_last_runs(&mut self, client: &Client) -> Result<LastRuns, PlanError> {
        let last_runs = if self.plan.reads_last_runs() {
            let discovery = discovery::discover_available(client)
                .await
                .map_err(|e| PlanError::Discovery(Box::new(e)))?;
            self.plan.read_last_runs(client, &discovery).await
        } else {
            LastRuns::Read { failed: Vec::new() }
        };
        self.count_reruns();
        Ok(last_runs)
    }

    /// Read the last runs of the plan's Jobs in `live`, the objects a plan
    /// made while connected listed.
    fn last_runs_from(&mut self, live: &LiveObjects) -> LastRuns {
        let last_runs = self.plan.last_runs_from(live);
        self.count_reruns();
        last_runs
    }

    /// Count as a certain write each Job that its failed last run makes run
    /// again. The digest leaves out how a write is shown, so it stays the
    /// same.
    fn count_reruns(&mut self) {
        let recreated: HashSet<&ResourceId> = self
            .plan
            .nodes()
            .iter()
            .filter(|n| matches!(n.action, ChangeAction::Replace(..)))
            .filter_map(|n| match &n.id {
                NodeId::Resource(rid) => Some(rid),
                _ => None,
            })
            .collect();
        for w in &mut self.objects.writes {
            if w.change == WriteChange::IfLastRunFailed && recreated.contains(&w.resource_id()) {
                w.change = WriteChange::Reapplied;
            }
        }
    }

    /// Return how many objects the run moves to this Kix's bookkeeping with
    /// the migration write ([`crate::cluster::migration_write`]).
    pub fn metadata_rewrites(&self) -> usize {
        self.migrations.count()
    }

    /// Return the failed Activation records whose leftovers the plan folded
    /// in. A run that finalizes supersedes them.
    pub fn consumed_failed(&self) -> &[String] {
        &self.consumed_failed
    }

    /// Remove orphans that another Kix cluster still deploys ([`keep_shared`])
    /// from the prune set and package diff on a plan made without a client
    /// (`--offline`).
    pub fn keep_shared(&mut self, shared: &[SharedOrphan]) {
        self.orphans
            .retain(|rid| !shared.iter().any(|s| &s.rid == rid));
        self.pkg_diff.keep_shared(shared);
        self.shared_orphans.extend(shared.iter().cloned());
        // The run releases each one, or its record keeps naming it.
        self.migrations
            .releases
            .extend(shared.iter().map(|s| s.rid.clone()));
    }

    /// Return the objects whose installer's fields a run takes over, each
    /// with what `shown` says the plan shows of it.
    fn handovers(
        &self,
        shown: impl Fn(&super::document::Adoption) -> Removes,
    ) -> crate::cluster::ops::Handovers {
        self.adopts
            .iter()
            .flatten()
            .map(|a| (a.resource_id(), shown(a)))
            .collect()
    }

    /// Return the order in which the prune deletes the plan's orphans.
    pub(crate) fn prune_order(&self) -> DeleteOrder {
        scheduler::prune_order(&self.orphans, &self.prior)
    }

    /// Run the engine over the plan with every write sent as a dry run, and
    /// return what the apiserver answered for each object. First ask what
    /// each forced apply takes ([`CheckedPlan::ask_takes_back`]), which the
    /// dry run and a later run check against. Nothing is written to the
    /// Activation record. The prune follows the plan's flags.
    pub async fn dry_run(
        &mut self,
        target: Target,
        config: SchedulerConfig,
        observer: Arc<dyn DeployObserver>,
    ) -> (Result<DeployResult, DeployError>, Vec<DryRunAnswer>) {
        self.ask_takes_back(&target).await;
        let dry = Arc::new(DryRun::new(
            target.client,
            target.discovery.into_resources(),
            self.cluster.clone(),
            self.force(),
            target.sops,
            self.migrations.clone(),
            self.handovers(|_| Removes::Asking),
        ));
        let result = scheduler::run_deploy(
            Cluster::dry_run(dry.clone()),
            self.plan.clone(),
            &self.orphans,
            &self.prior,
            self.ending(),
            &config,
            observer,
        )
        .await;
        let mut answers = dry.take_answers();
        note_removed(self.adopts.as_mut(), &answers);
        read_prune_controllers(&mut answers, &self.prune_order(), &*dry).await;
        read_prune_volumes(&mut answers, &*dry).await;
        self.plan.prune_deletes_data = Some(prune_deletes_data(&self.orphan_data(), &answers));
        (result, answers)
    }

    /// Run the engine over the checked plan, writing its Activation record
    /// with `receipt` as the provenance. Every write goes through `lock`'s
    /// guarded client, and the finalize commits the deploy on `lock`. The
    /// caller releases it. The prune follows the flags the check used.
    pub async fn run(
        mut self,
        target: Target,
        lock: Arc<Lock>,
        receipt: Option<Value>,
        config: SchedulerConfig,
        observer: Arc<dyn DeployObserver>,
    ) -> Result<DeployResult, DeployError> {
        self.plan.checks_build = self.checks_build();
        let ending = self.ending();
        let only = self.applied_instances();
        let force = self.force();
        let handovers = self.handovers(|a| match &a.removes {
            Some(fields) => Removes::Fields(fields.iter().map(|f| f.path.clone()).collect()),
            None => Removes::Unasked,
        });
        lock.stop_with(&config.cancel);
        let (cluster, _) = Cluster::new(
            KubeResources::new(
                lock.guarded(&target.client),
                target.discovery.into_resources(),
                self.cluster,
                force,
            )
            .with_migrations(self.migrations)
            .with_handovers(handovers)
            .with_recording(crate::cluster::ops::Recording::of_revisions(
                &self.revisions,
            )),
            RecordConfig {
                name: self.activation_name,
                // Created before the first node so a run that stops partway
                // leaves a record of what it was attempting. The plan applies
                // this same manifest again as its last node, which is then an
                // unchanged no-op.
                manifest: self.record,
                receipt,
                consumed_failed: self.consumed_failed,
                kept_orphans: self.kept_orphans,
                revisions: Some(self.revisions),
                build_hashes: self.build_hashes,
                only,
                mark_failed_on_abort: true,
                lock: Some(lock),
            },
            target.sops,
        );
        scheduler::run_deploy(
            cluster,
            self.plan,
            &self.orphans,
            &self.prior,
            ending,
            &config,
            observer,
        )
        .await
    }
}

/// Write into each of `adopts` the fields that `answers`, the API server's
/// answers to a dry run, say the deploy removes from it.
fn note_removed(adopts: Option<&mut Vec<super::document::Adoption>>, answers: &[DryRunAnswer]) {
    for adoption in adopts.into_iter().flatten() {
        let rid = adoption.resource_id();
        adoption.removes = answers
            .iter()
            .find(|a| a.rid == rid)
            .and_then(|a| match &a.outcome {
                // An apply that took no installer's fields over ends only
                // fields this Kix cluster applied before.
                DryRunOutcome::Applied(p) => match &p.removes {
                    Some(removes) => Some(removes.clone()),
                    None => Some(crate::cluster::handover::removed(
                        p.live.as_ref()?,
                        &p.result,
                        &p.result,
                    )),
                },
                _ => None,
            });
    }
}

/// Return the name of the Activation record of the build `graph`.
fn record_name(graph: &StoreGraph) -> Option<String> {
    graph
        .resources
        .values()
        .map(|r| &r.manifest)
        .find(|m| lifecycle::is_record(m))
        .and_then(|m| m.pointer("/metadata/name"))
        .and_then(Value::as_str)
        .map(str::to_string)
}

/// Return what a forced apply of `manifest` under `manager` would take from
/// other field managers on the object `rid`, read now, or `None` when Kix
/// cannot tell: the object is gone, the API server refused the question, the
/// answer names a field the object does not hold, or the object kept moving.
/// Return `None` too when the answer names a field another Kix cluster
/// holds, so the run applies the object without force and Kubernetes
/// refuses the conflict. Kix never forces a field away from another Kix
/// cluster.
async fn ask(
    api: &kube::Api<kube::api::DynamicObject>,
    rid: &ResourceId,
    manager: &crate::cluster::field_manager::FieldManager,
    manifest: &Value,
) -> Option<Vec<crate::cluster::drift::TakenField>> {
    use crate::cluster::apply::{self, Takes};
    use crate::cluster::field_manager::Manager;
    for _ in 0..apply::TAKEOVER_ATTEMPTS {
        let live = api.get_opt(&rid.name).await.ok()??;
        let sent = apply::bound_to(apply::forced_manifest(manifest, &live, manager), &live);
        match apply::takes_back(api, &rid.name, manager, &sent, &live).await {
            Ok(Takes::Fields(taken)) => {
                let other_cluster = |name: &str| {
                    Manager::parse(name).is_kix() && !manager.counts_as_own(Some(name))
                };
                return (!taken.iter().any(|t| other_cluster(&t.manager))).then_some(taken);
            }
            Ok(Takes::Moved) => continue,
            Ok(Takes::Unknown) | Err(_) => return None,
        }
    }
    None
}

/// Read the deploy lock of Kix cluster `cluster`, which a plan binds to, or
/// `None` when the account may not read it.
async fn read_head(client: &Client, cluster: &str) -> Result<Option<HeadRead>, PlanError> {
    match head::read(client, cluster).await {
        Ok(found) => Ok(Some(HeadRead::of(found.as_ref()))),
        Err(e) if errors::classify(&e) == errors::FailureClass::Forbidden => {
            tracing::warn!(
                cluster,
                "this account cannot read ActivationHead; skipping deploy lock check for this plan"
            );
            Ok(None)
        }
        Err(e) => Err(PlanError::ReadHead(Box::new(e))),
    }
}

/// Read the controllers of each object whose prune delete will wait for a
/// finalizer, so the plan can say whether something runs that removes it.
/// `order` names the controllers of each orphan.
async fn read_prune_controllers(
    answers: &mut [DryRunAnswer],
    order: &DeleteOrder,
    resources: &dyn ResourceIo,
) {
    for answer in answers {
        let DryRunOutcome::Pruned(PruneAnswer::Deleted(wait)) = &mut answer.outcome else {
            continue;
        };
        if wait.finalizers.is_empty() {
            continue;
        }
        for id in order.controllers().get(&answer.rid).into_iter().flatten() {
            wait.controllers
                .push(scheduler::read_controller(resources, id).await);
        }
    }
}

/// Read the volume of each PersistentVolumeClaim the prune deletes, so the
/// plan can say whether its data goes with it. A claim or volume Kix cannot
/// read is left without one.
async fn read_prune_volumes(answers: &mut [DryRunAnswer], resources: &dyn ResourceIo) {
    for answer in answers {
        let DryRunOutcome::Pruned(PruneAnswer::Deleted(wait)) = &mut answer.outcome else {
            continue;
        };
        wait.volume = crate::cluster::migrate::read_claim_volume(resources, &answer.rid).await;
    }
}

/// Return the orphans whose delete deletes data, or may
/// ([`crate::cluster::migrate::Judged::deletes_data`]), judged with the
/// volume the dry run read for each claim. The plan lists these first, and
/// the run reports the same set when its prune starts.
fn prune_deletes_data(
    data: &HashMap<ResourceId, crate::cluster::migrate::Judged>,
    answers: &[DryRunAnswer],
) -> HashSet<ResourceId> {
    let volumes: HashMap<&ResourceId, &crate::cluster::migrate::ClaimVolume> = answers
        .iter()
        .filter_map(|a| match &a.outcome {
            DryRunOutcome::Pruned(PruneAnswer::Deleted(wait)) => {
                wait.volume.as_ref().map(|v| (&a.rid, v))
            }
            _ => None,
        })
        .collect();
    data.iter()
        .filter(|(rid, judged)| judged.deletes_data(volumes.get(rid).copied()))
        .map(|(rid, _)| rid.clone())
        .collect()
}

/// Everything a deploy decides before it writes. Made only by
/// [`Planner::run`].
pub struct Planned {
    /// The new build, stamped, and refused if it would install Kix's own
    /// CRDs under a retired group.
    pub build: InstallableBuild,
    /// The build's manifests, with the `--record-annotation` values on the
    /// record once [`Planned::annotate_record`] has run.
    // Private so that annotate_record, which refuses Kix's own keys, is the
    // only way to change it.
    new_manifests: Vec<Value>,
    /// `None` under [`OldSide::LocalCache`], which plans without connecting.
    pub connected: Option<Connected>,
    pub baseline: Baseline,
    /// Against the Active closure only.
    pub migration_pairs: Vec<MigrationPair>,
    pub checked: CheckedPlan,
}

/// What a plan made while connected to the cluster read there.
pub struct Connected {
    pub client: Client,
    /// Which Kubernetes cluster `client` talks to, as the kubeconfig names it.
    pub connection: binding::Connection,
    pub last_runs: LastRuns,
    /// The Kix cluster's deploy lock as the plan read it, which the run
    /// binds to. `None` when the account may not read it; the run then
    /// fails when it takes the lock.
    pub head: Option<HeadRead>,
}

impl Planned {
    /// Return the client of a plan made while connected, or `None` for one
    /// made from the local cache.
    pub fn client(&self) -> Option<&Client> {
        self.connected.as_ref().map(|c| &c.client)
    }

    /// Return [`crate::build_source::Build::sops_sources`] for the new build.
    pub fn sops_sources(&mut self, placeholders: bool) -> Result<SopsSources, String> {
        self.build.sops_sources(placeholders)
    }

    pub fn new_manifests(&self) -> &[Value] {
        &self.new_manifests
    }

    /// Write `--record-annotation` pairs onto the Activation record, both
    /// where the engine creates it before the first node and where the plan
    /// applies it last, so the two stay the same manifest. The record's
    /// lifecycle writes are outside the objects check.
    ///
    /// Refuses a key under Kix's own domain ([`keys::is_kix_domain_key`]):
    /// Kix reads those off the record, the identity hash among them, and the
    /// check was made with the record's own values.
    pub fn annotate_record(&mut self, annotations: &[(String, String)]) -> Result<(), String> {
        if let Some((key, _)) = annotations
            .iter()
            .find(|(key, _)| keys::is_kix_domain_key(key))
        {
            return Err(format!(
                "the record annotation '{key}' is not allowed: Kix writes the keys under {} on the record",
                keys::DOMAIN
            ));
        }
        self.set_record_annotations(annotations);
        Ok(())
    }

    /// Write [`keys::WITHDRAWN_KIX`] onto the Activation record, so the
    /// record shows that a withdrawn Kix wrote it on purpose.
    pub fn note_withdrawn_kix(&mut self, version: &crate::version::Version) {
        self.set_record_annotations(&[(keys::WITHDRAWN_KIX.to_string(), version.release())]);
    }

    /// Write [`keys::DOWNGRADED_FROM`] onto the Activation record, so the
    /// record shows that an older minor of Kix wrote it on purpose over a
    /// cluster that Kix `from` deployed last.
    pub fn note_downgrade(&mut self, from: &crate::version::Version) {
        self.set_record_annotations(&[(keys::DOWNGRADED_FROM.to_string(), from.release())]);
    }

    fn set_record_annotations(&mut self, annotations: &[(String, String)]) {
        if annotations.is_empty() {
            return;
        }
        let annotate = |manifest: &mut Value| {
            if !lifecycle::is_record(manifest) {
                return;
            }
            let meta = manifest
                .as_object_mut()
                .and_then(|m| m.get_mut("metadata"))
                .and_then(Value::as_object_mut);
            if let Some(meta) = meta {
                let map = meta
                    .entry("annotations")
                    .or_insert_with(|| Value::Object(Default::default()));
                if let Some(map) = map.as_object_mut() {
                    for (k, v) in annotations {
                        map.insert(k.clone(), Value::String(v.clone()));
                    }
                }
            }
        };
        self.new_manifests.iter_mut().for_each(annotate);
        self.checked.record.iter_mut().for_each(annotate);
        for node in self.checked.plan.nodes.iter_mut() {
            if let ChangeAction::Apply(manifest) | ChangeAction::Replace(manifest, _) =
                &mut node.action
            {
                annotate(manifest);
            }
        }
    }

    /// Run [`hide_unbuilt`] on `answers`, against the new build and those the
    /// cluster ran. Also return the hidden values the deploy leaves in place.
    pub fn hide_live_values(
        &self,
        answers: &[DryRunAnswer],
    ) -> (Vec<DryRunAnswer>, Vec<LiveValueKept>) {
        let mut builds: HashMap<ResourceId, Vec<&Value>> = HashMap::new();
        for m in self.baseline.ran().chain(&self.new_manifests) {
            builds.entry(ResourceId::from_value(m)).or_default().push(m);
        }
        let mut kept = Vec::new();
        let answers = answers
            .iter()
            .map(|answer| {
                let mut answer = answer.clone();
                let builds = builds.get(&answer.rid).map_or(&[][..], Vec::as_slice);
                match &mut answer.outcome {
                    DryRunOutcome::Applied(p) => {
                        let before = p.live.clone();
                        let result = hide_unbuilt(&mut p.result, builds, before.as_ref());
                        if let Some(live) = &mut p.live {
                            let live = hide_unbuilt(live, builds, None);
                            let same = |path: &str| {
                                value_at(&p.result, path).is_some_and(|v| v == LIVE_VALUE_NOT_SHOWN)
                            };
                            kept.extend(
                                result
                                    .into_iter()
                                    .filter(|path| live.contains(path) && same(path))
                                    .map(|path| LiveValueKept {
                                        resource: answer.rid.display_id(),
                                        path,
                                    }),
                            );
                        }
                    }
                    DryRunOutcome::Replaced { live, .. } | DryRunOutcome::BeingDeleted { live } => {
                        if let Some(live) = live {
                            hide_unbuilt(live, builds, None);
                        }
                    }
                    DryRunOutcome::Refused(_) | DryRunOutcome::Pruned(_) => {}
                }
                answer
            })
            .collect();
        (answers, kept)
    }

    /// Replace the package diff's entries with what the apiserver answered
    /// in a dry run (`Overlay`), and return the drift the deploy reverts and
    /// the values deploys that did not finish wrote, which the plan folded
    /// in. `None` when the deployed build's manifests are not known (the old
    /// side was rebuilt from the live objects), so a commit's change and
    /// drift look the same; a first deploy has no deployed build and every
    /// change is intended.
    pub fn overlay(&mut self, answers: &[DryRunAnswer]) -> Option<Differences> {
        let baseline = &self.baseline;
        let first_deploy = baseline.active_hash().is_none() && baseline.active_manifests.is_empty();
        let deployed = (baseline.active_graph().is_some() || first_deploy).then(|| {
            baseline
                .active_manifests
                .iter()
                .map(|m| (ResourceId::from_value(m), m))
                .collect()
        });
        let known = deployed.is_some();
        let failed = baseline.failed();
        let mut folded: HashMap<ResourceId, Vec<(FoldedBy, &Value)>> = HashMap::new();
        for (closure, source) in failed.closures.iter().zip(&failed.sources) {
            let by = FoldedBy {
                record: source.activation.clone(),
                partly_deployed: failed.partly_deployed.contains(&source.activation),
            };
            for manifest in closure {
                folded
                    .entry(ResourceId::from_value(manifest))
                    .or_default()
                    .push((by.clone(), manifest));
            }
        }
        let found = Overlay {
            new_graph: self.build.graph(),
            deployed,
            folded,
            manager: baseline
                .tenancy
                .manager_of(&self.build.graph().cluster_name),
        }
        .apply(&mut self.checked.pkg_diff, answers);
        self.checked.relabel_reverted_writes();
        known.then_some(Differences {
            drift: found.drift,
            earlier: found.earlier,
        })
    }
}

/// The fields where the live cluster differs from the deployed build, from
/// [`Planned::overlay`].
#[derive(Debug, Default)]
pub struct Differences {
    /// Drift the deploy reverts.
    pub drift: Vec<DriftChange>,
    /// Values that deploys the plan folded in wrote.
    pub earlier: Vec<super::document::EarlierDeployChange>,
}

/// A plan made again from the live cluster after a plan made offline was
/// confirmed ([`Planner::recheck`]).
pub struct Replanned {
    pub checked: CheckedPlan,
    pub connected: Connected,
    /// The stateful migrations of the plan made from the live cluster, which
    /// the run must pass the same gate for as the confirmed plan did.
    pub migration_pairs: Vec<MigrationPair>,
}

/// Return the stateful migrations of `checked`, the plan of `new_manifests`
/// against `baseline`: objects that hold data and leave the build for
/// another, replaces that delete data, and objects whose data goes back to
/// an older version.
fn migration_pairs(
    checked: &CheckedPlan,
    new_manifests: &[Value],
    baseline: &Baseline,
) -> Vec<MigrationPair> {
    // A half-applied closure is not a previous intended state, so
    // pairing against it would invent migrations nobody declared.
    let mut pairs = detect_migration_pairs(
        new_manifests,
        &baseline.active_manifests,
        &baseline.instances(),
    );
    // A deploy with `--only` makes only the migrations whose new object
    // it writes. It deletes no old object.
    if checked.left_alone.is_some() {
        let written: HashSet<&ResourceId> = checked
            .plan
            .nodes()
            .iter()
            .filter_map(|n| match &n.id {
                NodeId::Resource(rid) if n.action.written().is_some() => Some(rid),
                _ => None,
            })
            .collect();
        pairs.retain(|pair| written.contains(&pair.target));
    }
    pairs.extend(with_older_data(
        replaces_losing_data(checked.plan.nodes().iter().map(|n| &n.action)),
        checked.older_data().iter().cloned(),
    ));
    pairs
}

/// Makes the plan of a deploy with `flags`, reporting what it finds to
/// `report`.
pub struct Planner<'a> {
    flags: PlanFlags,
    report: &'a dyn Fn(PlanEvent<'_>),
    settle: Option<Settle>,
}

/// The command a [`Planner`] plans for when it settles a held deploy lock
/// before it reads the cluster ([`Planner::settling`]).
#[derive(Debug, Clone)]
pub struct Settle {
    /// What a user typed, such as `kix deploy`, for the lock's hint.
    pub command: &'static str,
    pub purpose: head::Purpose,
}

impl<'a> Planner<'a> {
    /// Make a planner for `flags`. [`PlanFlags::only`] is sorted and holds
    /// each name once, whatever the caller passed.
    pub fn new(mut flags: PlanFlags, report: &'a dyn Fn(PlanEvent<'_>)) -> Self {
        flags.only = PlanFlags::only_of(&flags.only);
        Planner {
            flags,
            report,
            settle: None,
        }
    }

    /// Settle a deploy lock another run holds before reading the cluster,
    /// for a command that will take the lock ([`head::settle`]): refuse when
    /// the holder is alive, and take a dead holder's lock over and release
    /// it, so the plan reads the state the takeover left. `kix plan` does
    /// not settle: a read never waits for the lock.
    pub fn settling(mut self, settle: Settle) -> Self {
        self.settle = Some(settle);
        self
    }

    /// Plan a deploy of `build` against `old`: connect, unless the old side
    /// is the local cache, run [`TargetChecks::run`] against the Kubernetes
    /// cluster it connected to, then the three steps.
    pub async fn run(&self, build: InstallableBuild, old: &OldSide) -> Result<Planned, PlanError> {
        let new_graph = build.graph();
        let client = match old {
            OldSide::LocalCache => None,
            OldSide::Cluster(session) => {
                let session = session
                    .get_announced(|connection| (self.report)(PlanEvent::Connecting(connection)))
                    .await
                    .map_err(|e| PlanError::Connect(Box::new(e)))?;
                let client = session.client().clone();
                let connection = session.connection().clone();
                TargetChecks::of(new_graph)
                    .run(&client, &connection, self.report)
                    .await?;
                if let Some(settle) = &self.settle {
                    self.take_back(&client, new_graph, settle).await?;
                    refuse_older_operator(&client, &new_graph.cluster_name).await?;
                    self.settle_lock(&client, new_graph, settle).await?;
                }
                Some((client, connection))
            }
        };
        let baseline = match &client {
            Some((client, connection)) => {
                let baseline = Baseline::of_cluster(client, &build, self.report).await?;
                self.note_unbound(client, connection, new_graph, &baseline)
                    .await;
                baseline
            }
            None => Baseline::of_cache(&new_graph.cluster_name, self.report),
        };
        self.planned(build, baseline, client).await
    }

    /// Plan `build` again from the live cluster behind `client`, after
    /// `confirmed`, the plan of `build` made offline (`--offline`), was
    /// confirmed. `new_manifests` are the manifests that plan was made from,
    /// with the values `--record-annotation` put on the record.
    ///
    /// Return the plan made from the live cluster, which the run uses, or
    /// refuse when it writes, replaces, or deletes other objects than
    /// `confirmed` ([`super::offline::compare`]). The caller has already run
    /// the target checks, holds the returned plan's stateful migrations to
    /// the migration gate, and takes the deploy lock only after this
    /// returns.
    pub async fn recheck(
        &self,
        confirmed: &CheckedPlan,
        build: &InstallableBuild,
        new_manifests: &[Value],
        client: Client,
        connection: binding::Connection,
    ) -> Result<Replanned, PlanError> {
        let graph = build.graph();
        let cluster = &graph.cluster_name;
        if let Some(settle) = &self.settle {
            self.take_back(&client, graph, settle).await?;
            refuse_older_operator(&client, cluster).await?;
            self.settle_lock(&client, graph, settle).await?;
        }
        let baseline = Baseline::of_cluster(&client, build, self.report).await?;
        let ledger = ledger_for(&client, &baseline, graph, new_manifests).await?;
        let head = read_head(&client, cluster).await?;
        let live = read_live(
            &client,
            &listed_ids(new_manifests, Some(&ledger)),
            &made_ids(new_manifests),
        )
        .await?;
        let mut checked = self
            .check(
                graph,
                new_manifests,
                cluster,
                &baseline,
                Some((&client, &live)),
                Some(&ledger),
            )
            .await?;
        super::offline::compare(
            cluster,
            &connection,
            confirmed.objects(),
            checked.objects(),
            checked.shared_orphans(),
        )
        .map_err(PlanError::OfflinePlanDiffers)?;
        let last_runs = checked.last_runs_from(&live);
        let migration_pairs = migration_pairs(&checked, new_manifests, &baseline);
        Ok(Replanned {
            migration_pairs,
            checked,
            connected: Connected {
                client,
                connection,
                last_runs,
                head,
            },
        })
    }

    /// Settle a lock another run holds on the Kix cluster of `graph`, saying
    /// first who holds it ([`PlanEvent::LockHeld`]). A dead run's record is
    /// continued rather than marked `Failed` when it is this build's record.
    /// With [`PlanFlags::operator_removed`], take Kix cluster `cluster` back
    /// from the Kix operator ([`features::take_back`]) under its deploy lock,
    /// before the plan reads the records. Take the lock only when a record
    /// needs it, and read the records again under it. The writes raise the
    /// lock's generation when it is released, so a plan made before them is
    /// refused at its take.
    pub(crate) async fn take_back(
        &self,
        client: &Client,
        graph: &StoreGraph,
        settle: &Settle,
    ) -> Result<(), PlanError> {
        if !self.flags.operator_removed {
            return Ok(());
        }
        let cluster = graph.cluster_name.as_str();
        let failed = |e: features::TakeBackError| PlanError::TakeBack {
            cluster: cluster.to_string(),
            source: Box::new(e),
        };
        let discovery = discovery::discover_available(client)
            .await
            .map_err(|e| PlanError::Discovery(Box::new(e)))?;
        let opened = Records::open(client, &discovery).map_err(PlanError::Domain)?;
        let Some(records) = opened.records() else {
            return Ok(());
        };
        let driven = features::driven_by_older_operator(client, records, cluster)
            .await
            .map_err(|e| failed(e.into()))?;
        if driven.is_empty() {
            (self.report)(PlanEvent::NothingToTakeBack { cluster });
            return Ok(());
        }
        // The same request as the lock the deploy settles next, so a dead run
        // of this build is continued here too rather than marked `Failed`.
        let request = head::Request {
            cluster: cluster.to_string(),
            holder: head::Holder::cli(settle.command),
            purpose: settle.purpose,
            activation: record_name(graph),
            expect: None,
        };
        let held = head::read(client, cluster)
            .await
            .map_err(|e| PlanError::ReadHead(Box::new(e)))?
            .and_then(|h| h.lock().cloned());
        if let Some(held) = &held {
            (self.report)(PlanEvent::LockHeld(held));
        }
        let lock = head::take(client, request, head::system_clock(), &|_| {})
            .await
            .map_err(|e| PlanError::Lock(Box::new(e)))?;
        let guarded = lock.guarded(client);
        let taken = features::take_back(&guarded, &records.through(&guarded), cluster).await;
        let released = lock.release().await;
        let taken = taken.map_err(failed)?;
        released.map_err(|e| PlanError::Lock(Box::new(e.into())))?;
        if taken.is_empty() {
            (self.report)(PlanEvent::NothingToTakeBack { cluster });
        } else {
            (self.report)(PlanEvent::TookBack {
                cluster,
                taken: &taken,
            });
        }
        Ok(())
    }

    async fn settle_lock(
        &self,
        client: &Client,
        graph: &StoreGraph,
        settle: &Settle,
    ) -> Result<(), PlanError> {
        let cluster = &graph.cluster_name;
        let held = head::read(client, cluster)
            .await
            .map_err(|e| PlanError::ReadHead(Box::new(e)))?
            .and_then(|h| h.lock().cloned());
        let Some(held) = held else {
            return Ok(());
        };
        (self.report)(PlanEvent::LockHeld(&held));
        let request = head::Request {
            cluster: cluster.clone(),
            holder: head::Holder::cli(settle.command),
            purpose: settle.purpose,
            activation: record_name(graph),
            expect: None,
        };
        head::settle(client, request, head::system_clock(), &|_| {})
            .await
            .map_err(|e| PlanError::Lock(Box::new(e)))
    }

    /// Report [`PlanEvent::Unbound`] on the first deploy of a build whose
    /// definition names no Kubernetes cluster. A cluster with an Active
    /// record was deployed here before, so the note would only repeat.
    async fn note_unbound(
        &self,
        client: &Client,
        connection: &binding::Connection,
        graph: &StoreGraph,
        baseline: &Baseline,
    ) {
        if graph.kubernetes_uid.is_some() || baseline.active().is_some() {
            return;
        }
        let uid = binding::live_uid(client).await.ok();
        (self.report)(PlanEvent::Unbound {
            cluster: &graph.cluster_name,
            connection,
            uid: uid.as_deref(),
        });
    }

    /// Plan a rollback of Kix cluster `cluster` from its current record
    /// `current` to `build`, the build of an earlier record, through `client`,
    /// which talks to the Kubernetes cluster of `connection`.
    /// The baseline is [`Baseline::of_record`]. The rollback command makes
    /// its own target checks before this, because a rollback must not be
    /// refused for a Kubernetes upgrade during an incident. A consumer's
    /// rollback is still held to its platform's grant, because the platform
    /// may have given the namespace of the earlier build to something else.
    pub async fn rollback(
        &self,
        build: InstallableBuild,
        records: &Records,
        current: &Record,
        client: Client,
        connection: binding::Connection,
    ) -> Result<Planned, PlanError> {
        let cluster = build.graph().cluster_name.clone();
        let consumer = ConsumerBuild::of(build.graph()).map(ConsumerBuild::rolled_back);
        if let Some(unchecked) = &check_grant(&client, &cluster, consumer.as_ref()).await? {
            (self.report)(PlanEvent::GrantUnchecked(unchecked));
        }
        refuse_older_operator(&client, &cluster).await?;
        let baseline = Baseline::of_record(records, &cluster, current, self.report).await?;
        self.planned(build, baseline, Some((client, connection)))
            .await
    }

    /// Plan `build` against `baseline`. With a client, first list the
    /// build's objects on the cluster ([`read_live`]), so the plan writes
    /// again each unchanged object the cluster no longer holds and reads
    /// the last runs of its Jobs.
    async fn planned(
        &self,
        build: InstallableBuild,
        baseline: Baseline,
        client: Option<(Client, binding::Connection)>,
    ) -> Result<Planned, PlanError> {
        let new_graph = build.graph();
        let new_manifests = manifests_of(new_graph);
        let ledger = match &client {
            Some((client, _)) => {
                Some(ledger_for(client, &baseline, new_graph, &new_manifests).await?)
            }
            None => None,
        };
        let read = match client {
            Some((client, connection)) => {
                let head = read_head(&client, &new_graph.cluster_name).await?;
                let live = read_live(
                    &client,
                    &listed_ids(&new_manifests, ledger.as_ref()),
                    &made_ids(&new_manifests),
                )
                .await?;
                Some((client, connection, live, head))
            }
            None => None,
        };
        let mut checked = self
            .check(
                new_graph,
                &new_manifests,
                &new_graph.cluster_name,
                &baseline,
                read.as_ref().map(|(client, _, live, _)| (client, live)),
                ledger.as_ref(),
            )
            .await?;
        let migration_pairs = migration_pairs(&checked, &new_manifests, &baseline);
        let connected = read.map(|(client, connection, live, head)| Connected {
            last_runs: checked.last_runs_from(&live),
            client,
            connection,
            head,
        });
        Ok(Planned {
            build,
            new_manifests,
            connected,
            baseline,
            migration_pairs,
            checked,
        })
    }

    /// Compute the changes of `new_graph` against `baseline` and build the
    /// checked deploy plan and package diff. Fails unless every write and
    /// delete of the engine plan is shown in the package diff. `cluster` is
    /// the Kix cluster whose records the baseline came from. With a `client`,
    /// orphans that another Kix cluster still deploys are kept and the plan's
    /// prune section lists every other orphan; without one, `kix deploy`
    /// checks the orphans once it connects. With a `client`, the plan also
    /// writes again each unchanged object the cluster no longer holds. The
    /// caller reads the last runs of the plan's Jobs
    /// ([`CheckedPlan::read_last_runs`]).
    pub async fn plan(
        &self,
        new_graph: &StoreGraph,
        cluster: &str,
        baseline: &Baseline,
        client: Option<&Client>,
    ) -> Result<CheckedPlan, PlanError> {
        let new_manifests = manifests_of(new_graph);
        let ledger = match client {
            Some(client) => Some(ledger_for(client, baseline, new_graph, &new_manifests).await?),
            None => None,
        };
        let live = match client {
            Some(client) => Some(
                read_live(
                    client,
                    &listed_ids(&new_manifests, ledger.as_ref()),
                    &made_ids(&new_manifests),
                )
                .await?,
            ),
            None => None,
        };
        self.check(
            new_graph,
            &new_manifests,
            cluster,
            baseline,
            client.zip(live.as_ref()),
            ledger.as_ref(),
        )
        .await
    }

    /// Compute what `new_manifests` change against the build of `baseline`
    /// ([`Baseline::changes`]), for a plan that did not read the cluster
    /// (`--offline`). An object the build leaves unchanged is written again
    /// under `--reconcile`. The run's kept-orphans revision carries the
    /// current record's forward unexamined.
    fn changes(&self, new_manifests: &[Value], baseline: &Baseline) -> Changes {
        let actions = baseline.changes(new_manifests, |_| self.flags.reconcile);
        let orphans = actions
            .iter()
            .filter_map(|action| match action {
                ChangeAction::Orphan(rid) => Some(rid.clone()),
                _ => None,
            })
            .collect();
        Changes {
            actions,
            orphans,
            kept_orphans: KeptOrphans {
                carry_current: true,
                ..KeptOrphans::default()
            },
            force: HashSet::new(),
            reasons: HashMap::new(),
            consumed: None,
            orphan_manifests: Vec::new(),
            migrations: Migrations::default(),
            orphan_migrations: Vec::new(),
            adopts: None,
            older_data: builds_going_back(new_manifests, &baseline.active_manifests),
        }
    }

    /// Decide what `new_manifests` change with the one planner
    /// ([`decide::decide`]), from `live`, the objects of the build and the
    /// ones `ledger` names as the cluster holds them.
    fn decided(
        &self,
        new_manifests: &[Value],
        ledger: &Ledger,
        live: &LiveObjects,
    ) -> Result<Changes, PlanError> {
        let made: HashSet<ResourceId> = lifecycle::made_by(new_manifests).collect();
        let decided = decide::decide(
            new_manifests,
            &made,
            live,
            ledger,
            self.flags.reconcile,
            true,
        )
        .map_err(|e| PlanError::ReadForbidden(Box::new(e)))?;
        if !decided.lost.is_empty() {
            (self.report)(PlanEvent::NotHeld(&decided.lost));
        }
        let mut force = HashSet::new();
        let mut reasons = HashMap::new();
        let mut actions = Vec::with_capacity(decided.decisions.len() + decided.orphans.len());
        for decision in decided.decisions {
            if decision.label.reverts_drift() {
                force.insert(decision.id.clone());
            }
            if let Some(reason) = write_reason(&decision.label) {
                reasons.insert(decision.id, reason);
            }
            actions.push(decision.action);
        }
        let orphan_manifests = decided
            .orphans
            .iter()
            .filter_map(|rid| match live.get(rid) {
                Live::Present(obj) => Some(crate::manifest::types::to_manifest_value(obj)),
                Live::Absent | Live::Unserved | Live::Unread => None,
            })
            .collect();
        actions.extend(decided.orphans.iter().cloned().map(ChangeAction::Orphan));
        // The plan read every kept orphan it could from the cluster. The
        // run's kept-orphans revision names again the ones whose kind the
        // cluster does not serve, and carries nothing else forward.
        let kept_orphans = KeptOrphans {
            unknown: decided.unknown,
            ..KeptOrphans::default()
        };
        Ok(Changes {
            actions,
            orphans: decided.orphans,
            kept_orphans,
            force,
            reasons,
            consumed: Some(ledger.taken_in().to_vec()),
            orphan_manifests,
            orphan_migrations: decided.orphan_migrations,
            adopts: Some(decided.adopts),
            older_data: decided.older_data,
            migrations: Migrations {
                objects: decided.migrations.into_iter().collect(),
                renamed: decided.renamed.into_iter().collect(),
                releases: Vec::new(),
                record: ledger.record().map(str::to_string),
            },
        })
    }

    /// Run [`Planner::plan`] over the manifests of `new_graph`. `read` is
    /// the client of a plan made while connected and the build's objects it
    /// listed.
    async fn check(
        &self,
        new_graph: &StoreGraph,
        new_manifests: &[Value],
        cluster: &str,
        baseline: &Baseline,
        read: Option<(&Client, &LiveObjects)>,
        ledger: Option<&Ledger>,
    ) -> Result<CheckedPlan, PlanError> {
        let partial = !self.flags.only.is_empty();
        if partial {
            match baseline.active() {
                None => return Err(PlanError::OnlyFirstDeploy(cluster.to_string())),
                // The operator repairs the build of a record it deployed on
                // every requeue, so it would put back what this deploy
                // applies and delete the objects it adds.
                Some(active) if active.operator_driven => {
                    return Err(PlanError::OnlyUnderOperator {
                        cluster: cluster.to_string(),
                        record: active.name.clone(),
                    });
                }
                Some(_) => {}
            }
        }
        let client = read.map(|(client, _)| client);
        let Changes {
            actions,
            orphans,
            kept_orphans,
            force,
            reasons,
            consumed,
            orphan_manifests,
            mut migrations,
            orphan_migrations,
            adopts,
            mut older_data,
        } = match (ledger, read) {
            (Some(ledger), Some((_, live))) => self.decided(new_manifests, ledger, live)?,
            _ => self.changes(new_manifests, baseline),
        };
        // A deploy with `--only` leaves every orphan alone, so it does not
        // ask which ones another Kix cluster deploys. The one planner read
        // every orphan and the tenancy already.
        let (orphans, shared_orphans) = match (read, ledger) {
            _ if partial => (orphans, Vec::new()),
            (Some((_, live)), Some(_)) => {
                baseline
                    .tenancy
                    .complete_for_others()
                    .map_err(|e| PlanError::Tenancy(Box::new(e)))?;
                inventory::split_shared_orphans_listed(orphans, live, &baseline.tenancy)
            }
            (Some((client, _)), None) => keep_shared(client, cluster, orphans).await?,
            (None, _) => (orphans, Vec::new()),
        };
        migrations.releases = match read {
            Some((_, live)) => inventory::releases_of(
                &shared_orphans,
                live,
                &crate::cluster::field_manager::FieldManager::of(cluster),
            ),
            None => shared_orphans.iter().map(|s| s.rid.clone()).collect(),
        };
        let resource_graph =
            ResourceGraph::from_manifests(new_manifests).map_err(PlanError::Graph)?;
        let mut plan = DeployPlan::from_graph_and_changes(&resource_graph, &actions)
            .map_err(PlanError::Marker)?;

        let record = lifecycle::record_of(new_manifests);
        let activation_name = record.and_then(|m| {
            m.pointer("/metadata/name")
                .and_then(Value::as_str)
                .map(str::to_string)
        });
        let activation_identity_hash =
            record.and_then(|m| keys::get(m, keys::IDENTITY_HASH).map(str::to_string));

        let mut pkg_diff = diff_sent(
            &baseline.diff_side(new_graph),
            new_graph,
            baseline.unrecorded(),
        );
        pkg_diff.keep_shared(&shared_orphans);
        let aliased = pkg_diff.aliased_moves();
        if !aliased.is_empty() {
            return Err(PlanError::AliasedMove(aliased));
        }

        // `--only` narrows the plan to the instances it names and what they
        // depend on. What the plan shows and what the run writes are both
        // that part, so the objects check below holds them to each other.
        let (orphans, shared_orphans, kept_orphans, consumed_failed, selection) = if partial {
            let selection = select_only(
                &self.flags.only,
                new_graph,
                cluster,
                &mut plan,
                &mut pkg_diff,
                orphans.len(),
            )?;
            migrations.releases.clear();
            migrations.objects.retain(|rid| {
                plan.nodes()
                    .iter()
                    .any(|n| matches!(&n.id, NodeId::Resource(r) if r == rid))
            });
            (
                Vec::new(),
                Vec::new(),
                Default::default(),
                Vec::new(),
                Some(selection),
            )
        } else {
            (
                orphans,
                shared_orphans,
                kept_orphans,
                consumed.unwrap_or_else(|| baseline.failed().consumed.clone()),
                None,
            )
        };

        // The live object of an orphan says what it is now. An earlier
        // build may name a different object with the same kind and name.
        let baseline_manifests = baseline.manifests();
        let orphan_markers = import_markers(&[&orphan_manifests, &baseline_manifests], &orphans);
        let prior = {
            let manifests =
                crate::cluster::apply::baseline_manifests(baseline_manifests, orphan_manifests);
            match ledger {
                Some(ledger) => ledger.prior(manifests),
                None => Prior::of_build(manifests),
            }
        };
        pkg_diff.keep_declared(&prior.keep);
        let listed_deletes: &[ResourceId] = match client {
            Some(_) => &orphans,
            None => &[],
        };
        let mut objects = objects::of(
            &pkg_diff.shown,
            new_graph,
            &plan,
            &deletes_of(self.flags.prune, &orphans, &prior.keep),
            listed_deletes,
            baseline.ran(),
        )
        .map_err(PlanError::Unshown)?;
        for write in &mut objects.writes {
            write.reason = reasons.get(&write.resource_id()).cloned();
        }
        // Before the lock is taken, so a build no deploy can record stops
        // here with a message that names the instance.
        let revisions = RevisionSet::of(cluster, new_graph);
        revisions
            .check_size()
            .map_err(|e| PlanError::RevisionTooLarge(Box::new(e)))?;
        // An orphan the prune deletes needs no migration write, and a deploy
        // with `--only` keeps none.
        let deleted: HashSet<ResourceId> = deletes_of(self.flags.prune, &orphans, &prior.keep)
            .into_iter()
            .collect();
        migrations.objects.extend(
            orphan_migrations
                .into_iter()
                .filter(|rid| orphans.contains(rid) && !deleted.contains(rid)),
        );
        check_kept_orphans_size(
            cluster,
            self.flags.prune,
            &orphans,
            &deleted,
            &shared_orphans,
            &prior,
            &kept_orphans,
        )?;

        pkg_diff.replaces =
            super::document::Replaced::of_changes(plan.nodes().iter().map(|n| &n.action));
        // The live object names the version that was last applied, also when
        // the deploy that applied it failed later. `decide` has refused the
        // plan if this account may not read an object of the build.
        match read {
            Some((_, live)) => {
                pkg_diff.set_data_version_changes(new_manifests, |id| match live.get(id) {
                    Live::Present(obj) if obj.metadata.deletion_timestamp.is_none() => {
                        let annotations = obj.metadata.annotations.as_ref();
                        Before::of(annotations.and_then(|a| keys::get_meta(a, keys::DATA_VERSION)))
                    }
                    Live::Present(_) | Live::Absent | Live::Unserved | Live::Unread => {
                        Before::NoObject
                    }
                })
            }
            None => pkg_diff.set_data_version_changes(
                new_manifests,
                Before::in_manifests(&baseline.active_manifests),
            ),
        }
        // A deploy with `--only` adopts only the objects it writes, and
        // takes only their data back to an older version.
        let written: HashSet<ResourceId> = plan
            .nodes()
            .iter()
            .filter_map(|n| match &n.action {
                ChangeAction::Apply(m) | ChangeAction::Replace(m, _) => {
                    Some(ResourceId::from_value(m))
                }
                ChangeAction::Skip(_) | ChangeAction::Orphan(_) => None,
            })
            .collect();
        older_data.retain(|pair| written.contains(&pair.target));
        let adopts = adopts.map(|adopts| {
            adopts
                .into_iter()
                .filter(|a| written.contains(&a.id))
                .map(|a| super::document::Adoption {
                    group: a.id.group,
                    kind: a.id.kind,
                    namespace: a.id.namespace,
                    name: a.id.name,
                    uid: a.uid,
                    managers: a.managers,
                    removes: None,
                })
                .collect()
        });
        let record_current = partial
            || activation_name.is_none()
            || baseline.active().map(|a| &a.name) == activation_name.as_ref();
        // The current record names this build or none, or the build is
        // checked anyway.
        let ended_well = partial || baseline.active().is_none_or(Record::ended_well);
        Ok(CheckedPlan {
            flags: self.flags.clone(),
            build_hashes: crate::cluster::revision::convert::BuildHashes::of(new_manifests),
            plan,
            orphans,
            orphan_markers,
            shared_orphans,
            kept_orphans,
            pkg_diff,
            objects,
            activation_name,
            activation_identity_hash,
            record: record.cloned(),
            consumed_failed,
            record_current,
            ended_well,
            cluster: cluster.to_string(),
            prior,
            revisions,
            target_checks: TargetChecks::of(new_graph),
            left_alone: selection.as_ref().map(|s| s.left_alone),
            needed: selection.map(|s| s.needed).unwrap_or_default(),
            force: force.into_iter().map(|rid| (rid, None)).collect(),
            migrations,
            converts: ledger.is_some_and(Ledger::converts),
            adopts,
            older_data,
        })
    }
}

/// Return the ledger of the one planner for the Kix cluster `baseline` was
/// read for, through `client`, for a deploy of `new_manifests`. When a
/// record a run needs has no revision map, the run gives it revisions first
/// ([`crate::cluster::revision::convert`]). The plan lists every object that
/// carries Kix's label, computes the same conversion, and reads the records
/// as the run will find them. It reads each lost revision `new_graph` names
/// from it, beside the local builds the read used
/// ([`crate::cluster::tenancy::Tenancy::with_rebuilt`]). Refuse when the
/// tenancy could not read what this Kix cluster's records name, because the
/// plan could not tell which objects are orphans.
async fn ledger_for(
    client: &Client,
    baseline: &Baseline,
    new_graph: &StoreGraph,
    new_manifests: &[Value],
) -> Result<Ledger, PlanError> {
    use crate::cluster::revision::convert;
    let take_in_stopped = !baseline.failed().left_out;
    let tenancy = &baseline.tenancy;
    let own = tenancy.own_records();
    let current = convert::current_of(tenancy.own_current(), own);
    let listed = tenancy.own_listed_revisions();
    let conversion = if convert::targets(current, own, &listed).is_empty() {
        crate::cluster::revision::Conversion::default()
    } else {
        let discovery = discovery::discover_available(client)
            .await
            .map_err(|e| PlanError::Discovery(Box::new(e)))?;
        let sweep = inventory::list_managed(client, &discovery)
            .await
            .map_err(|e| PlanError::Reconstruct(e.to_string()))?;
        convert::refuse_partial_listing(current, own, &listed, &sweep.unavailable)
            .map_err(|e| PlanError::Conversion(Box::new(e)))?;
        convert::plan(
            &tenancy.cluster,
            current,
            own,
            &listed,
            &sweep.managed,
            &sweep.forbidden,
            &convert::BuildHashes::of(new_manifests),
        )
        .map_err(|e| PlanError::Conversion(Box::new(e)))?
    };
    let converted = tenancy
        .with_conversion(&conversion)
        .with_rebuilt(&[new_graph]);
    let mut ledger =
        Ledger::of(&converted, take_in_stopped).map_err(|e| PlanError::Tenancy(Box::new(e)))?;
    ledger.set_converts(!conversion.is_empty());
    let record =
        lifecycle::record_of(new_manifests).and_then(|m| keys::get(m, keys::IDENTITY_HASH));
    ledger.deploying(record);
    Ok(ledger)
}

/// Refuse when a record of Kix cluster `cluster` is driven by a Kix operator
/// older than this Kix ([`crate::cluster::activation::features::operator_without_revisions`]),
/// before a command that will take the lock plans anything.
pub(crate) async fn refuse_older_operator(client: &Client, cluster: &str) -> Result<(), PlanError> {
    let discovery = discovery::discover_available(client)
        .await
        .map_err(|e| PlanError::Discovery(Box::new(e)))?;
    let opened = Records::open(client, &discovery).map_err(PlanError::Domain)?;
    let Some(records) = opened.records() else {
        return Ok(());
    };
    match crate::cluster::activation::features::operator_without_revisions(client, records, cluster)
        .await
    {
        Ok(None) => Ok(()),
        Ok(Some(refusal)) => Err(PlanError::OperatorWithoutRevisions(Box::new(refusal))),
        Err(e) => Err(PlanError::OperatorFeatures(Box::new(e))),
    }
}

/// Return the objects the build makes ([`lifecycle::made_by`]).
fn made_ids(new_manifests: &[Value]) -> Vec<ResourceId> {
    lifecycle::made_by(new_manifests).collect()
}

/// Return the objects a plan lists on the cluster: those `new_manifests`
/// make, and those `ledger` names that the build does not make.
fn listed_ids(new_manifests: &[Value], ledger: Option<&Ledger>) -> Vec<ResourceId> {
    let made: HashSet<ResourceId> = lifecycle::made_by(new_manifests).collect();
    let candidates: Vec<ResourceId> = ledger
        .map(|l| l.candidates(&made).cloned().collect())
        .unwrap_or_default();
    made.into_iter().chain(candidates).collect()
}

/// Return what the plan document says about a write labelled `label`, or
/// `None` for a change the new build makes.
fn write_reason(label: &Label) -> Option<WriteReason> {
    match label {
        Label::AppliedByRecord(record) => Some(WriteReason::AppliedByRecord {
            record: record.clone(),
        }),
        Label::LeftByDegraded(record) => Some(WriteReason::LeftByDegraded {
            record: record.clone(),
        }),
        Label::AppliedHashMissing => Some(WriteReason::AppliedHashMissing),
        Label::RevertsDrift(report)
        | Label::Unfinished {
            drift: Some(report),
            ..
        } => Some(WriteReason::RevertsDrift {
            changed_by: super::document::DriftOwner::of_report(report),
        }),
        Label::HeldByOtherCluster(report) => Some(WriteReason::HeldByOtherCluster {
            changed_by: super::document::DriftOwner::of_report(report),
        }),
        Label::Unfinished {
            record,
            drift: None,
        } => Some(WriteReason::UnfinishedDeploy {
            record: record.clone(),
        }),
        Label::Intended | Label::Reconciled | Label::Unchanged | Label::DriftReported(_) => None,
    }
}

/// What [`select_only`] chose and left out.
struct Selection {
    /// The instances the named ones need, which the deploy applies in full
    /// too, sorted.
    needed: Vec<String>,
    left_alone: LeftAlone,
}

/// Narrow `plan` and `pkg_diff` to the instances `only` names in the build
/// `graph` of Kix cluster `cluster`, and return what the narrowed plan
/// applies besides them and what it leaves out of the whole build's plan,
/// which deletes `orphans` objects.
///
/// An instance is its PackageInstance and every object the build's package
/// index lists under it. The PackageInstance depends only on its namespace
/// and its kind's CRD, so the package index names the instance's objects.
/// The selection starts from the named instances' objects and adds what
/// they depend on. Whenever it holds an object of an instance, it takes
/// every object of that instance, so no instance is left half at the new
/// build. An object outside every instance, such as a Namespace or a CRD,
/// is taken alone.
fn select_only(
    only: &[String],
    graph: &StoreGraph,
    cluster: &str,
    plan: &mut DeployPlan,
    pkg_diff: &mut PackageDiff,
    orphans: usize,
) -> Result<Selection, PlanError> {
    let mut members: BTreeMap<String, Vec<NodeId>> = BTreeMap::new();
    for p in graph.packages.values() {
        let ids = p
            .resource_paths
            .iter()
            .chain([&p.store_path])
            .filter_map(|path| graph.resources.get(path))
            .map(|node| NodeId::Resource(ResourceId::from_value(&node.manifest)));
        members.entry(p.key()).or_default().extend(ids);
    }
    let mut instances_of: HashMap<&NodeId, Vec<&str>> = HashMap::new();
    for (key, ids) in &members {
        for id in ids {
            instances_of.entry(id).or_default().push(key);
        }
    }
    // The objects that go with each object: those of every instance that
    // lists it.
    let together: HashMap<NodeId, Vec<NodeId>> = instances_of
        .iter()
        .map(|(id, keys)| {
            let ids = keys
                .iter()
                .flat_map(|k| members[*k].iter().cloned())
                .collect();
            ((*id).clone(), ids)
        })
        .collect();

    let unknown: Vec<String> = only
        .iter()
        .filter(|name| members.get(name.as_str()).is_none_or(Vec::is_empty))
        .cloned()
        .collect();
    if !unknown.is_empty() {
        return Err(PlanError::UnknownInstances(UnknownInstances {
            cluster: cluster.to_string(),
            unknown,
            valid: members.keys().cloned().collect(),
        }));
    }
    let roots: HashSet<NodeId> = only
        .iter()
        .flat_map(|name| members[name.as_str()].iter().cloned())
        .collect();
    let left = plan.retain_closure(&roots, |id| together.get(id).map_or(&[][..], Vec::as_slice));
    let writes = left
        .iter()
        .filter_map(|n| n.action.written())
        .filter(|m| !lifecycle::is_record(m))
        .count();
    let kept: HashSet<ResourceId> = plan
        .nodes()
        .iter()
        .filter_map(|n| match &n.id {
            NodeId::Resource(rid) => Some(rid.clone()),
            NodeId::Synthetic(_) => None,
        })
        .collect();
    let needed = members
        .iter()
        .filter(|(key, ids)| {
            !only.contains(key)
                && ids
                    .iter()
                    .any(|id| matches!(id, NodeId::Resource(rid) if kept.contains(rid)))
        })
        .map(|(key, _)| key.clone())
        .collect();
    pkg_diff.retain_objects(&kept);
    Ok(Selection {
        needed,
        left_alone: LeftAlone { writes, orphans },
    })
}

/// List each kind of `ids` on the cluster behind `client`, once.
async fn read_live(
    client: &Client,
    ids: &[ResourceId],
    made: &[ResourceId],
) -> Result<LiveObjects, PlanError> {
    let discovery = discovery::discover_available(client)
        .await
        .map_err(|e| PlanError::Discovery(Box::new(e)))?;
    let mut live = LiveObjects::list(client, &discovery, ids)
        .await
        .map_err(|e| PlanError::ReadLive(Box::new(e)))?;
    // An object made without Kix's label is not in the listing. The plan
    // reads each one the build makes, so it shows the deploy taking it over.
    live.read_unlabelled(client, &discovery, made)
        .await
        .map_err(|e| PlanError::ReadLive(Box::new(e)))?;
    Ok(live)
}

fn manifests_of(graph: &StoreGraph) -> Vec<Value> {
    graph
        .resources
        .values()
        .map(|r| r.manifest.clone())
        .collect()
}

/// Return the orphans that a run's prune deletes under `PrunePolicy::Delete`,
/// excluding kinds protected by `lifecycle::never_pruned`.
/// Refuse a plan whose run would write a kept-orphans revision too large
/// to store, as the run finalizes after every apply and every delete. The
/// revision names what the run keeps when it goes as planned: each orphan
/// the prune does not delete, and with `--skip-orphan-check` the orphans
/// another Kix cluster shares, which the run does not release. It is built
/// as the run builds it ([`kept_orphans_revision`]), without the current
/// record's kept orphans that an offline plan carries forward unread.
fn check_kept_orphans_size(
    cluster: &str,
    prune: PrunePolicy,
    orphans: &[ResourceId],
    deleted: &HashSet<ResourceId>,
    shared: &[SharedOrphan],
    prior: &Prior,
    kept: &KeptOrphans,
) -> Result<(), PlanError> {
    let unshared = if prune == PrunePolicy::Skip {
        shared
    } else {
        &[]
    };
    let wanted = orphans
        .iter()
        .filter(|rid| !deleted.contains(*rid))
        .chain(unshared.iter().map(|s| &s.rid));
    let Some(revision) = kept_orphans_revision(cluster, wanted, prior, &kept.unknown, None) else {
        return Ok(());
    };
    if revision.stored_bytes() <= crate::cluster::revision::MAX_BYTES {
        return Ok(());
    }
    Err(PlanError::RevisionTooLarge(Box::new(
        crate::cluster::revision::TooLarge {
            what: "the list of orphaned objects this deploy keeps".to_string(),
            objects: revision.spec.objects.len(),
            bytes: revision.stored_bytes(),
            next: "Pass `--prune` to delete orphaned objects during this deploy, or run `kix gc` first to delete orphaned objects kept from earlier deploys.",
        },
    )))
}

/// Return the orphans a run with prune policy `prune` deletes: none
/// without `--prune`, and never one that `keep` leaves on the cluster.
pub(crate) fn deletes_of(
    prune: PrunePolicy,
    orphans: &[ResourceId],
    keep: &KeptWhenRemoved,
) -> Vec<ResourceId> {
    if prune != PrunePolicy::Delete {
        return Vec::new();
    }
    orphans
        .iter()
        .filter(|rid| keep.never_pruned(rid).is_none())
        .cloned()
        .collect()
}

/// Split `orphans` into the ones to prune and the ones another Kix cluster's
/// current Activation record still names. Reads each candidate, then the
/// records.
///
/// Two Kix clusters on one Kubernetes cluster can both contain an object,
/// such as an identical ClusterRole. When one of them drops it from its
/// build, the comparison of builds plans it as an orphan, but the other
/// cluster's current build still contains it. Every command that prunes
/// from a plan passes its orphans through here so the plan lists such an
/// object as kept, and deletes through `cluster::prune_guard::PruneGuard`,
/// which checks again at the delete.
pub async fn keep_shared(
    client: &Client,
    cluster: &str,
    orphans: Vec<ResourceId>,
) -> Result<(Vec<ResourceId>, Vec<SharedOrphan>), PlanError> {
    if orphans.is_empty() {
        return Ok((orphans, Vec::new()));
    }
    let discovery = discovery::discover_available(client)
        .await
        .map_err(|e| PlanError::Discovery(Box::new(e)))?;
    let records = Records::open(client, &discovery).map_err(PlanError::Domain)?;
    inventory::split_shared_orphans_live(client, &discovery, &records, orphans, cluster)
        .await
        .map_err(|e| PlanError::SharedOrphans(Box::new(e)))
}

/// Split `candidates` into the ones `kix gc` may delete and the ones a
/// pending record of Kix cluster `cluster` names: a deploy that is queued,
/// deploying, failed, or partly deployed
/// ([`crate::cluster::tenancy::Tenancy::pending_records_of`]). Reads each
/// candidate, then the records.
pub async fn keep_held(
    client: &Client,
    cluster: &str,
    candidates: Vec<ResourceId>,
) -> Result<(Vec<ResourceId>, Vec<inventory::HeldObject>), PlanError> {
    if candidates.is_empty() {
        return Ok((candidates, Vec::new()));
    }
    let discovery = discovery::discover_available(client)
        .await
        .map_err(|e| PlanError::Discovery(Box::new(e)))?;
    let records = Records::open(client, &discovery).map_err(PlanError::Domain)?;
    inventory::split_held_live(client, &discovery, &records, candidates, cluster)
        .await
        .map_err(|e| PlanError::HeldObjects(Box::new(e)))
}

/// Return each of `orphans` that is an import marker. Each orphan is
/// judged by its manifest in the first of `sources` that has one, so pass
/// the live objects first and earlier builds after them. A build no longer
/// applies markers, so a marker on the cluster is one that an older Kix
/// applied, and `kix gc` or `kix deploy --prune` deletes it like any other
/// orphan.
pub fn import_markers(sources: &[&[Value]], orphans: &[ResourceId]) -> HashSet<ResourceId> {
    let orphans: HashSet<&ResourceId> = orphans.iter().collect();
    let mut judged: HashMap<ResourceId, bool> = HashMap::new();
    for manifest in sources.iter().flat_map(|s| s.iter()) {
        let rid = ResourceId::from_value(manifest);
        if orphans.contains(&rid) {
            judged
                .entry(rid)
                .or_insert_with(|| lifecycle::is_marker(manifest));
        }
    }
    judged
        .into_iter()
        .filter_map(|(rid, marker)| marker.then_some(rid))
        .collect()
}

/// Return each CustomResourceDefinition that an orphan of `old_manifests`
/// declares and that no other object of `old_manifests` and none of `added`
/// declares, with the orphan: the definition itself when it is an orphan,
/// else the first reference to it.
pub fn kinds_leaving<'a>(
    old_manifests: &[Value],
    orphans: &[ResourceId],
    added: impl Iterator<Item = &'a Value>,
) -> Vec<(ResourceId, String)> {
    let orphans: HashSet<&ResourceId> = orphans.iter().collect();
    let mut kept: HashSet<String> = added.filter_map(declared_crd).collect();
    let mut leaving: BTreeMap<String, ResourceId> = BTreeMap::new();
    for m in old_manifests {
        let Some(crd) = declared_crd(m) else {
            continue;
        };
        let rid = ResourceId::from_value(m);
        if !orphans.contains(&rid) {
            kept.insert(crd);
            continue;
        }
        let is_definition = rid.group_kind() == kinds::CUSTOM_RESOURCE_DEFINITION;
        let replace = match leaving.get(&crd) {
            None => true,
            Some(by) => is_definition && by.group_kind() != kinds::CUSTOM_RESOURCE_DEFINITION,
        };
        if replace {
            leaving.insert(crd, rid);
        }
    }
    leaving
        .into_iter()
        .filter(|(crd, _)| !kept.contains(crd))
        .map(|(crd, rid)| (rid, crd))
        .collect()
}

/// Return the name of the CustomResourceDefinition that `manifest` declares:
/// its own name when it is one, or its target when it is an import marker
/// for one.
fn declared_crd(manifest: &Value) -> Option<String> {
    if GroupKind::of_manifest(manifest) == kinds::CUSTOM_RESOURCE_DEFINITION {
        return manifest
            .pointer("/metadata/name")
            .and_then(Value::as_str)
            .map(str::to_string);
    }
    match crate::cluster::readiness::import_target_from_manifest(manifest) {
        Ok(Some(target)) if target.kind == "CustomResourceDefinition" => Some(target.name),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cluster::fake_api::FakeApi;
    use crate::manifest::lifecycle::{PHASE_ACTIVE, PHASE_DEGRADED, PHASE_SUPERSEDED};
    use crate::manifest::types::CLUSTER_SCOPED;
    use serde_json::json;

    /// An orphan is an import marker when its manifest says so, whatever its
    /// name. A marker that is not an orphan is not listed.
    #[test]
    fn import_markers_are_read_from_the_manifests() {
        let instance = |name: &str, mode: Option<&str>| {
            let mut m = json!({
                "apiVersion": keys::API_VERSION,
                "kind": "PackageInstance",
                "metadata": { "name": name },
            });
            if let Some(mode) = mode {
                m["metadata"]["annotations"] = json!({ (keys::MODE): mode });
            }
            m
        };
        let manifests = [
            instance("database", Some("import")),
            instance("crd-ref-lookalike", None),
            instance("staying", Some("import")),
        ];
        let orphans: Vec<ResourceId> = manifests[..2].iter().map(ResourceId::from_value).collect();
        let markers = import_markers(&[&manifests], &orphans);
        assert_eq!(markers, HashSet::from([orphans[0].clone()]));
    }

    /// A package replaced by an import of the same name leaves its real
    /// PackageInstance on the cluster. The live object decides, so the
    /// orphan is not an import marker although an earlier build's manifest
    /// of that name is one. Without a live object the build's manifest
    /// decides.
    #[test]
    fn the_live_object_decides_whether_an_orphan_is_a_marker() {
        let instance = |marker: bool| {
            let mut m = json!({
                "apiVersion": keys::API_VERSION,
                "kind": "PackageInstance",
                "metadata": { "name": "database", "namespace": "data" },
            });
            if marker {
                m["metadata"]["annotations"] = json!({ (keys::MODE): "import" });
            }
            m
        };
        let live = [instance(false)];
        let built = [instance(true)];
        let orphans = [ResourceId::from_value(&live[0])];
        assert!(import_markers(&[&live, &built], &orphans).is_empty());
        assert_eq!(
            import_markers(&[&[], &built], &orphans),
            HashSet::from([orphans[0].clone()])
        );
    }

    fn record(cluster: &str, hash: &str) -> Value {
        json!({
            "apiVersion": keys::API_VERSION,
            "kind": "Activation",
            "metadata": {
                "name": format!("rec-{hash}"),
                "labels": { (keys::CLUSTER_LABEL): cluster },
                "annotations": { (keys::IDENTITY_HASH): hash },
            },
            "status": { "phase": PHASE_ACTIVE },
        })
    }

    fn rid(kind: &str, ns: &str, name: &str) -> ResourceId {
        ResourceId::new("", kind, ns, name)
    }

    /// An object of the build this account may not GET may exist without
    /// Kix's label, so it reads as unread, which stops a plan, and names
    /// its resource.
    #[tokio::test]
    async fn an_object_the_plan_may_not_get_is_unread() {
        let api = FakeApi::new([]);
        api.fail_next("/api/v1/namespaces/app/configmaps/hidden", 1, 403);
        let hidden = rid("ConfigMap", "app", "hidden");
        let live = read_live(
            &api.client(),
            std::slice::from_ref(&hidden),
            std::slice::from_ref(&hidden),
        )
        .await
        .unwrap();
        assert!(matches!(
            live.get(&hidden),
            crate::cluster::inventory::Live::Unread
        ));
        assert_eq!(live.forbidden_resource(&hidden), Some("configmaps"));
    }

    /// An add-on API that does not answer stops the plan only when the plan
    /// must read an object of its group. Objects of every other kind are
    /// read as usual.
    #[tokio::test]
    async fn an_unavailable_api_stops_only_a_read_of_its_group() {
        let api = FakeApi::new([]);
        api.fail_next("/apis/batch/v1", u32::MAX, 503);
        let config_map = rid("ConfigMap", "app", "c");
        let job = ResourceId::new("batch", "Job", "app", "j");

        let live = read_live(&api.client(), std::slice::from_ref(&config_map), &[])
            .await
            .unwrap();
        assert!(matches!(
            live.get(&config_map),
            crate::cluster::inventory::Live::Absent
        ));

        let err = read_live(&api.client(), &[config_map, job], &[])
            .await
            .unwrap_err()
            .to_string();
        assert!(err.contains("`batch/v1`"), "{err}");
        assert!(err.contains("kubectl get apiservices"), "{err}");
    }

    /// The plan reads the controller of each prune delete that waits for a
    /// finalizer, and reads nothing for a delete with no finalizer or an
    /// object whose kind names no controller.
    #[tokio::test]
    async fn the_plan_reads_the_controller_of_a_delete_that_waits() {
        use crate::cluster::ops::scripted::{Behaviour, NodeScript, ScriptedOps};
        use crate::cluster::preview::DeleteWait;
        use crate::cluster::readiness::ControllerState;
        let manifest = |kind: &str, name: &str, hash: &str, deps: &str| {
            json!({
                "apiVersion": if kind == "Deployment" { "apps/v1" } else { "v1" },
                "kind": kind,
                "metadata": {
                    "name": name,
                    "namespace": "app",
                    "annotations": {
                        (keys::IDENTITY_HASH): hash,
                        (keys::DEPENDS_ON): deps,
                    },
                },
            })
        };
        let order = DeleteOrder::of_build(&[
            manifest("ConfigMap", "held", "h1", "controller:op"),
            manifest("ConfigMap", "free", "h2", "controller:op"),
            manifest("ConfigMap", "plain", "h3", ""),
            manifest("Deployment", "operator", "op", ""),
        ]);
        let operator = ResourceId::new("apps", "Deployment", "app", "operator");
        let ops = ScriptedOps::new();
        ops.script(
            operator.clone(),
            NodeScript {
                live: Behaviour::Now(Ok(None)),
                ..NodeScript::default()
            },
        );
        let deleted = |rid: ResourceId, finalizers: &[&str]| DryRunAnswer {
            rid,
            outcome: DryRunOutcome::Pruned(PruneAnswer::Deleted(DeleteWait {
                finalizers: finalizers.iter().map(|f| f.to_string()).collect(),
                ..DeleteWait::default()
            })),
        };
        let mut answers = vec![
            deleted(rid("ConfigMap", "app", "held"), &["example.com/hold"]),
            deleted(rid("ConfigMap", "app", "free"), &[]),
            deleted(rid("ConfigMap", "app", "plain"), &["example.com/hold"]),
        ];
        read_prune_controllers(&mut answers, &order, &ops).await;
        let controllers = |i: usize| match &answers[i].outcome {
            DryRunOutcome::Pruned(PruneAnswer::Deleted(w)) => w.controllers.clone(),
            other => panic!("{other:?}"),
        };
        let held = controllers(0);
        assert_eq!(held.len(), 1);
        assert_eq!(held[0].id, operator);
        assert_eq!(held[0].state, ControllerState::Missing);
        assert!(controllers(1).is_empty());
        assert!(controllers(2).is_empty());
    }

    /// Kix cluster `a` drops a ClusterRole and a ConfigMap that `b` still
    /// deploys, and a ConfigMap only `a` had: the plan keeps the first two.
    /// The unnamespaced ConfigMap is read in `default`, where it was applied.
    #[tokio::test]
    async fn orphans_another_cluster_still_deploys_are_kept() {
        let api = FakeApi::new([
            record("a", "a1"),
            record("b", "b1"),
            json!({
                "apiVersion": "rbac.authorization.k8s.io/v1",
                "kind": "ClusterRole",
                "metadata": { "name": "shared", "annotations": { (keys::ACTIVATIONS): "a1,b1" } },
            }),
            json!({
                "apiVersion": "v1",
                "kind": "ConfigMap",
                "metadata": {
                    "name": "shared-cm",
                    "namespace": "default",
                    "annotations": { (keys::ACTIVATIONS): "a1,b1" },
                },
            }),
            json!({
                "apiVersion": "v1",
                "kind": "ConfigMap",
                "metadata": {
                    "name": "mine",
                    "namespace": "app",
                    "annotations": { (keys::ACTIVATIONS): "a1" },
                },
            }),
        ]);
        let cluster_role = ResourceId::new(
            "rbac.authorization.k8s.io",
            "ClusterRole",
            CLUSTER_SCOPED,
            "shared",
        );
        let orphans = vec![
            cluster_role,
            rid("ConfigMap", CLUSTER_SCOPED, "shared-cm"),
            rid("ConfigMap", "app", "mine"),
        ];
        let (prune, kept) = keep_shared(&api.client(), "a", orphans).await.unwrap();
        assert_eq!(prune, vec![rid("ConfigMap", "app", "mine")]);
        let kept: Vec<&str> = kept.iter().map(|s| s.rid.name.as_str()).collect();
        assert_eq!(kept, vec!["shared", "shared-cm"]);
    }

    fn failed_record(name: &str) -> Value {
        json!({
            "apiVersion": keys::API_VERSION,
            "kind": "Activation",
            "metadata": {
                "name": name,
                "labels": { (keys::CLUSTER_LABEL): "bundle-test" },
                "annotations": { (keys::IDENTITY_HASH): "f1" },
            },
            "status": { "phase": crate::manifest::lifecycle::PHASE_FAILED },
        })
    }

    async fn phase(client: &Client, name: &str) -> String {
        let discovery = discovery::discover_resources(client).await.unwrap();
        let records = Records::open(client, &discovery)
            .unwrap()
            .into_records()
            .unwrap();
        let api = kube::Api::<kube::api::DynamicObject>::all_with(
            client.clone(),
            records.watch_resource(),
        );
        let record = api.get(name).await.unwrap();
        record.data["status"]["phase"]
            .as_str()
            .unwrap_or_default()
            .to_string()
    }

    /// Plan a redeploy of the `bundle-test` build over itself, with
    /// the failed record `rec-failed` folded in.
    /// Return a plan that changes no object, of a build whose record
    /// `current` names as the cluster's current record, with the failed
    /// record `rec-failed` folded in.
    fn plan_over(current: Option<&str>) -> CheckedPlan {
        let build = crate::plan::fixtures::bundle_test();
        let mut baseline = crate::plan::fixtures::deployed(Some(&build));
        baseline.failed.consumed = vec!["rec-failed".to_string()];
        baseline.active = current.map(|name| crate::cluster::activation::Record {
            name: name.to_string(),
            phase: crate::manifest::lifecycle::PHASE_ACTIVE.to_string(),
            ..Default::default()
        });
        crate::plan::fixtures::plan(&baseline, &build, crate::plan::fixtures::flags(&[])).unwrap()
    }

    /// Return a plan that changes no object, of the build the cluster's
    /// current record names.
    fn unchanged_plan() -> CheckedPlan {
        let build = crate::plan::fixtures::bundle_test();
        let name = record_name(&crate::plan::fixtures::stamp(&build).0).unwrap();
        plan_over(Some(&name))
    }

    /// After a stopped deploy, the dry run finds that the live object differs
    /// from the build, and the package view lists it as changed. The write
    /// of that object is then a modification, not a re-apply of an
    /// unchanged object, while a re-apply the view does not list stays one.
    #[test]
    fn a_write_the_dry_run_finds_changed_is_not_a_reapply() {
        let mut checked = unchanged_plan();
        let write = |name: &str| crate::plan::document::ObjectWrite {
            kind: "ConfigMap".into(),
            namespace: "web".into(),
            name: name.into(),
            store_hash: "h".into(),
            package: "web/web".into(),
            change: WriteChange::Reapplied,
            group: String::new(),
            reason: None,
            replaced: false,
        };
        checked.objects.writes = vec![write("reverted"), write("same")];
        checked
            .pkg_diff
            .changed
            .push(super::super::PackageChangeDiff {
                key: "web/web".into(),
                old_version: None,
                new_version: None,
                resource_diffs: vec![(write("reverted").resource_id(), Vec::new())],
                dep_affected_resources: Vec::new(),
                added_resources: Vec::new(),
                removed_resources: Vec::new(),
                kept_on_cluster: Vec::new(),
            });
        checked.relabel_reverted_writes();
        let changes: Vec<(&str, WriteChange)> = checked
            .objects
            .writes
            .iter()
            .map(|w| (w.name.as_str(), w.change))
            .collect();
        assert_eq!(
            changes,
            [
                ("reverted", WriteChange::Modified),
                ("same", WriteChange::Reapplied)
            ]
        );
    }

    /// The `unchanged` count of a plan with nothing to do is what a run of
    /// the same plan reports.
    #[tokio::test(start_paused = true)]
    async fn nothing_to_do_counts_what_a_run_reports_unchanged() {
        use crate::cluster::scheduler::{self, OnErrorPolicy, PrunePolicy, SchedulerConfig};
        let checked = unchanged_plan();
        let read = LastRuns::Read { failed: vec![] };
        let (Start::Nothing { unchanged } | Start::Supersede { unchanged }) = checked.start(&read)
        else {
            panic!("the plan has nothing to do");
        };
        let config = SchedulerConfig {
            timeout: std::time::Duration::from_secs(300),
            on_error: OnErrorPolicy::Continue,
            cancel: crate::cluster::cancel::CancelToken::new(),
            concurrency: scheduler::CONCURRENCY,
            stall: crate::cluster::watchdog::StallPolicy::off(),
            check_unchanged: true,
            names_flags: true,
        };
        let ran = scheduler::run_scripted(
            std::sync::Arc::new(crate::cluster::ops::scripted::ScriptedOps::new()),
            checked.plan().clone(),
            &[],
            &[],
            scheduler::Ending::Finalize(PrunePolicy::WarnOnly),
            &config,
            std::sync::Arc::new(crate::cluster::stream::NullObserver),
        )
        .await
        .unwrap();
        assert!(unchanged > 0);
        assert_eq!(ran.unchanged, unchanged);
        assert_eq!(ran.created + ran.configured + ran.failed, 0);
    }

    /// A first deploy to a cluster that serves none of Kix's kinds passes
    /// the dry run. The build carries no CRD for the deployment record or the
    /// package instances, and Kix installs those CRDs when the deploy takes
    /// its lock, so their objects are not checked rather than refused.
    #[tokio::test]
    async fn a_first_deploy_to_a_cluster_without_kix_kinds_passes_the_dry_run() {
        use crate::cluster::classify::{DeployScope, Verdict, classify};
        use crate::cluster::scheduler::{self, OnErrorPolicy, SchedulerConfig};
        use crate::plan::document::UncheckedReason;

        let build = crate::plan::fixtures::bundle_test();
        let mut checked = crate::plan::fixtures::plan(
            &Baseline::empty(),
            &build,
            crate::plan::fixtures::flags(&[]),
        )
        .unwrap();
        let (_, manifests) = crate::plan::fixtures::stamp(&build);
        let api = FakeApi::new([]);
        api.serve_no_kix_kinds();
        let target = Target::connect(api.client(), crate::build_source::SopsSources::Local)
            .await
            .unwrap();
        let served = target.discovery().to_vec();
        let config = SchedulerConfig {
            timeout: std::time::Duration::from_secs(5),
            on_error: OnErrorPolicy::Continue,
            cancel: crate::cluster::cancel::CancelToken::new(),
            concurrency: scheduler::CONCURRENCY,
            stall: crate::cluster::watchdog::StallPolicy::off(),
            check_unchanged: true,
            names_flags: true,
        };
        let (_, answers) = checked
            .dry_run(
                target,
                config,
                std::sync::Arc::new(crate::cluster::stream::NullObserver),
            )
            .await;
        let scope = DeployScope {
            cluster: &checked.cluster,
            build: &manifests,
            plan: checked.plan(),
            served: &served,
        };
        let verdicts = classify(&answers, &scope);
        let refused: Vec<String> = verdicts
            .iter()
            .filter(|(_, v)| matches!(v, Verdict::Refused(_)))
            .map(|(rid, v)| format!("{} {v:?}", rid.display_id()))
            .collect();
        assert!(refused.is_empty(), "{refused:#?}");
        let mut by_kix: Vec<&str> = verdicts
            .iter()
            .filter(|(_, v)| {
                matches!(
                    v,
                    Verdict::NotChecked {
                        reason: UncheckedReason::CrdInstalledByKix,
                        ..
                    }
                )
            })
            .map(|(rid, _)| rid.kind.as_str())
            .collect();
        by_kix.sort();
        by_kix.dedup();
        assert_eq!(by_kix, ["Activation", "PackageInstance"]);
    }

    /// A plan with nothing to do starts no run, so no finalize supersedes
    /// the failed records it folded in. `start` says the deploy supersedes
    /// them and writes nothing, and `supersede_failed` marks them, for
    /// `kix deploy` and `kix rollback` alike.
    #[tokio::test]
    async fn nothing_to_do_supersedes_the_failed_records_the_plan_folded_in() {
        let checked = unchanged_plan();
        let read = LastRuns::Read { failed: vec![] };
        assert_eq!(checked.work(&read), Work::Nothing);

        let api = FakeApi::new([failed_record("rec-failed")]);
        let client = api.client();
        assert_eq!(
            checked.start(&read),
            Start::Supersede {
                unchanged: checked.plan().nodes().len(),
            }
        );
        assert!(checked.writes(&read));
        assert_eq!(
            phase(&client, "rec-failed").await,
            crate::manifest::lifecycle::PHASE_FAILED,
            "deciding writes nothing"
        );
        assert_eq!(checked.supersede_failed(&client).await, 1);
        assert_eq!(phase(&client, "rec-failed").await, PHASE_SUPERSEDED);
    }

    /// A plan that changes no object still starts a run when the cluster's
    /// current record names another build, or when there is none, as after
    /// a failed first deploy that applied every object. The run's finalize
    /// makes this build's record current and supersedes the failed records,
    /// so `start` leaves them alone.
    #[tokio::test]
    async fn nothing_to_change_under_another_record_makes_this_record_current() {
        let read = LastRuns::Read { failed: vec![] };
        for current in [None, Some("rec-other")] {
            let checked = plan_over(current);
            assert_eq!(checked.work(&read), Work::RecordOnly, "{current:?}");
            let api = FakeApi::new([failed_record("rec-failed")]);
            let client = api.client();
            assert_eq!(checked.start(&read), Start::Run);
            assert_eq!(
                phase(&client, "rec-failed").await,
                crate::manifest::lifecycle::PHASE_FAILED
            );
        }
    }

    /// A run checks the whole build unless it writes and deletes nothing over
    /// a record whose last deploy ended well. One with `--only` never does.
    #[test]
    fn a_run_checks_the_build_unless_the_last_deploy_proved_it() {
        let good = unchanged_plan;
        assert!(!good().checks_build());

        // An orphan counts only when the run deletes it.
        let mut orphan = good();
        orphan.orphans = vec![rid("ConfigMap", "app", "old")];
        assert!(!orphan.checks_build());
        orphan.flags.prune = PrunePolicy::Delete;
        assert!(orphan.checks_build());

        assert!(plan_over(Some("rec-other")).checks_build());
        assert!(plan_over(None).checks_build());

        let unfinished = |phase: &str, since: Option<&str>| Record {
            phase: phase.into(),
            unfinished_since: since.map(str::to_string),
            ..Default::default()
        };
        let mut checked = good();
        checked.note_last_deploy(&unfinished(PHASE_ACTIVE, Some("2026-11-25T10:00:00Z")));
        assert_eq!(checked.unproven(), Some(Unproven::Unfinished));
        assert!(checked.checks_build());
        checked.note_last_deploy(&unfinished(PHASE_DEGRADED, None));
        assert!(checked.checks_build());
        checked.flags.only = vec!["app/web".into()];
        assert!(!checked.checks_build());
    }

    /// A Job whose last run failed, or a Job Kix could not read, gives the
    /// run work to do. The run starts and its finalize supersedes the failed
    /// records, so `start` leaves them alone.
    #[tokio::test]
    async fn jobs_to_report_or_read_start_the_run() {
        let checked = unchanged_plan();
        let failed = LastRuns::Read {
            failed: vec![rid("Job", "app", "migrate")],
        };
        for last_runs in [failed, LastRuns::Unreadable] {
            assert_eq!(checked.work(&last_runs), Work::JobsOnly);
            let api = FakeApi::new([failed_record("rec-failed")]);
            let client = api.client();
            assert_eq!(checked.start(&last_runs), Start::Run);
            assert_eq!(
                phase(&client, "rec-failed").await,
                crate::manifest::lifecycle::PHASE_FAILED
            );
        }
    }

    /// Give platform `prod` a current record that grants consumer `acme` the
    /// namespaces `namespaces`.
    fn platform_granting(namespaces: Value) -> Value {
        json!({
            "apiVersion": keys::API_VERSION,
            "kind": "Activation",
            "metadata": {
                "name": "prod-1",
                "labels": {
                    "app.kubernetes.io/managed-by": "kix",
                    keys::CLUSTER_LABEL: "prod",
                },
            },
            "spec": { "instances": {}, "consumers": { "acme": {
                "interface": "/nix/store/x.json",
                "sha256": "aa",
                "grant": { "namespaces": namespaces },
            } } },
            "status": { "phase": crate::manifest::lifecycle::PHASE_ACTIVE },
        })
    }

    /// The `bundle-test` build as consumer `acme` of platform `prod`, holding
    /// only the objects in a namespace.
    fn consumer_graph() -> StoreGraph {
        let mut graph = crate::plan::fixtures::bundle_test();
        let own = graph.activation_path.clone();
        graph.resources.retain(|path, node| {
            let id = ResourceId::from_value(&node.manifest);
            *path == own || id.namespace != crate::manifest::types::CLUSTER_SCOPED
        });
        graph.resources.get_mut(&own).unwrap().manifest["spec"]["interfaces"] = json!({
            "prod": { "consumer": "acme", "path": "kix-interface/prod.json", "sha256": "aa" }
        });
        graph
    }

    /// The checks read the platform's record each time they run, so a build
    /// that `kix plan` accepted is refused at deploy once the platform has
    /// narrowed the grant.
    #[tokio::test]
    async fn a_grant_narrowed_after_the_plan_refuses_the_deploy() {
        let checks = TargetChecks::of(&consumer_graph());
        let connection = binding::Connection::Context {
            name: Some("prod".into()),
            server: None,
        };
        let api = FakeApi::new([platform_granting(json!({ "*": {} }))]);
        let silent = |event: PlanEvent<'_>| panic!("{event:?}");
        checks
            .run(&api.client(), &connection, &silent)
            .await
            .unwrap();

        api.patch_object("Activation", "prod-1", |record| {
            *record = platform_granting(json!({ "acme-*": {} }));
        });
        let err = checks
            .run(&api.client(), &connection, &silent)
            .await
            .unwrap_err();
        assert!(
            matches!(err, PlanError::Target(TargetError::Grant(_))),
            "{err}"
        );
    }

    /// A platform whose record says nothing about the grant, as one that an
    /// older Kix built, does not stop the deploy. The command shows a
    /// warning.
    #[tokio::test]
    async fn a_platform_that_records_no_grant_is_reported() {
        let mut record = platform_granting(json!({}));
        record["spec"]["consumers"]["acme"]
            .as_object_mut()
            .unwrap()
            .remove("grant");
        let api = FakeApi::new([record]);
        let events = std::sync::Mutex::new(Vec::new());
        let report = |event: PlanEvent<'_>| events.lock().unwrap().push(format!("{event:?}"));
        let connection = binding::Connection::Context {
            name: Some("prod".into()),
            server: None,
        };
        TargetChecks::of(&consumer_graph())
            .run(&api.client(), &connection, &report)
            .await
            .unwrap();
        let events = events.into_inner().unwrap();
        assert_eq!(events.len(), 1, "{events:?}");
        assert!(events[0].starts_with("GrantUnchecked"), "{events:?}");
    }

    /// Run [`Planner::note_unbound`] for the `bundle-test` build,
    /// with `uid` as its `cluster.kubernetes.uid` and `active` as the
    /// cluster's Active record, against a cluster whose `kube-system` UID is
    /// `live-uid`. Return the events it reported.
    async fn unbound_events(uid: Option<&str>, active: Option<Value>) -> Vec<String> {
        let api = FakeApi::new([crate::cluster::fake_api::kube_system("live-uid")]);
        let mut graph = crate::plan::fixtures::bundle_test();
        graph.kubernetes_uid = uid.map(str::to_string);
        let mut baseline = Baseline::empty();
        baseline.active = active.map(|r| Record::of(&serde_json::from_value(r).unwrap()));
        let connection = binding::Connection::Context {
            name: Some("prod".into()),
            server: Some("https://prod.example:6443".into()),
        };
        let events = std::sync::Mutex::new(Vec::new());
        let report = |event: PlanEvent<'_>| events.lock().unwrap().push(format!("{event:?}"));
        let flags = super::super::document::PlanFlags {
            prune: PrunePolicy::WarnOnly,
            reconcile: false,
            force_conflicts: false,
            accept_migrations: false,
            operator_removed: false,
            prune_first: false,
            only: Vec::new(),
        };
        Planner::new(flags, &report)
            .note_unbound(&api.client(), &connection, &graph, &baseline)
            .await;
        events.into_inner().unwrap()
    }

    /// The first deploy of a definition that names no Kubernetes cluster
    /// says so, with the UID that would bind it to this one. A bound
    /// definition, and a cluster deployed here before, say nothing.
    #[tokio::test]
    async fn a_first_deploy_of_an_unbound_definition_says_how_to_bind_it() {
        let events = unbound_events(None, None).await;
        assert_eq!(events.len(), 1, "{events:?}");
        assert!(events[0].starts_with("Unbound"), "{events:?}");
        assert!(events[0].contains("live-uid"), "{events:?}");
        assert!(events[0].contains("prod.example"), "{events:?}");

        assert!(unbound_events(Some("live-uid"), None).await.is_empty());
        let active = record("bundle-test", "abc");
        assert!(unbound_events(None, Some(active)).await.is_empty());
    }

    /// Build a [`Planned`] for the `bundle-test` fixture as a first
    /// deploy without connecting.
    fn planned() -> Planned {
        struct Carried;
        impl crate::build_source::CarriedBuild for Carried {
            fn sops_files(&mut self) -> Result<std::collections::HashMap<String, Vec<u8>>, String> {
                Ok(Default::default())
            }
            fn provenance(&self) -> crate::build_source::Provenance {
                Default::default()
            }
            fn deployed_build(&self, _identity_hash: &str) -> Result<Option<StoreGraph>, String> {
                Ok(None)
            }
            fn warnings(&self) -> Vec<crate::eval::library_record::LibraryRecord> {
                Vec::new()
            }
        }
        let bytes: &[u8] = crate::eval::fixtures::BUNDLE_TEST_JSON;
        let graph = crate::plan::fixtures::bundle_test();
        let build = crate::build_source::Build::carried(bytes.to_vec(), "bundle-test", |_| {
            Ok((Carried, graph))
        })
        .unwrap()
        .installable()
        .unwrap();
        let baseline = Baseline::empty();
        let flags = super::super::document::PlanFlags {
            prune: PrunePolicy::WarnOnly,
            reconcile: false,
            force_conflicts: false,
            accept_migrations: false,
            operator_removed: false,
            prune_first: false,
            only: Vec::new(),
        };
        let new_manifests = manifests_of(build.graph());
        let checked = futures::executor::block_on(Planner::new(flags, &|_| {}).check(
            build.graph(),
            &new_manifests,
            "bundle-test",
            &baseline,
            None,
            None,
        ))
        .unwrap();
        Planned {
            build,
            new_manifests,
            connected: None,
            baseline,
            migration_pairs: Vec::new(),
            checked,
        }
    }

    #[test]
    fn a_live_value_no_build_sets_is_named_and_not_shown() {
        let mut p = planned();
        let built = json!({"apiVersion": "v1", "kind": "ConfigMap",
            "metadata": {"name": "adopted", "namespace": "app"}, "data": {"k": "ours"}});
        p.new_manifests.push(built.clone());
        let mut live = built.clone();
        live["data"] = json!({"k": "made-up-1", "theirs": "made-up-2", "by-webhook": "made-up-3"});
        let mut result = live.clone();
        result["data"]["k"] = json!("ours");
        result["data"]["by-webhook"] = json!("made-up-4");
        let answer = DryRunAnswer {
            rid: ResourceId::from_value(&built),
            outcome: DryRunOutcome::Applied(Box::new(crate::cluster::apply::ApplyPreview {
                live: Some(live),
                result,
                not_kept: Vec::new(),
                removes: None,
            })),
        };
        let (answers, kept) = p.hide_live_values(&[answer]);
        let DryRunOutcome::Applied(shown) = &answers[0].outcome else {
            panic!("{answers:?}");
        };
        let hidden = LIVE_VALUE_NOT_SHOWN;
        assert_eq!(
            shown.live.as_ref().unwrap()["data"],
            json!({"k": hidden, "theirs": hidden, "by-webhook": hidden})
        );
        let changed = crate::cluster::owned_view::LIVE_VALUE_CHANGED_NOT_SHOWN;
        assert_eq!(
            shown.result["data"],
            json!({"k": "ours", "theirs": hidden, "by-webhook": changed})
        );
        let resource = "ConfigMap/adopted@app".to_string();
        let path = "$.data.theirs".to_string();
        assert_eq!(kept, [LiveValueKept { resource, path }]);
    }

    /// Return the value of annotation `key` on the build's manifests, the
    /// initial record, and the plan's record node.
    fn record_annotation(p: &Planned, key: &str) -> Vec<Option<String>> {
        let applied = p.checked.plan.nodes.iter().filter_map(|n| match &n.action {
            ChangeAction::Apply(m) if lifecycle::is_record(m) => Some(m),
            _ => None,
        });
        lifecycle::record_of(&p.new_manifests)
            .into_iter()
            .chain(&p.checked.record)
            .chain(applied)
            .map(|m| {
                m.pointer("/metadata/annotations")
                    .and_then(|a| a.get(key))
                    .and_then(Value::as_str)
                    .map(str::to_string)
            })
            .collect()
    }

    /// `--record-annotation` cannot set a key Kix reads off the record,
    /// under its domain, a subdomain of it, or a retired domain; the plan
    /// keeps the record it was checked with. Another key lands on every
    /// copy of the record.
    #[test]
    fn a_record_annotation_under_kix_domain_is_refused() {
        let mut p = planned();
        let hash = keys::IDENTITY_HASH.to_string();
        let before = record_annotation(&p, &hash);
        for key in [
            hash.clone(),
            format!("operator.{}/x", keys::DOMAIN),
            format!("{}/x", crate::legacy_domain::DOMAINS[0]),
        ] {
            let err = p
                .annotate_record(&[("team".into(), "a".into()), (key.clone(), "forged".into())])
                .unwrap_err();
            assert!(err.contains(&format!("'{key}'")), "{err}");
        }
        assert_eq!(record_annotation(&p, &hash), before);
        assert!(record_annotation(&p, "team").iter().all(Option::is_none));

        p.annotate_record(&[("example.com/ticket".into(), "T-1".into())])
            .unwrap();
        let ticket = record_annotation(&p, "example.com/ticket");
        assert_eq!(ticket, vec![Some("T-1".to_string()); 3]);
    }

    #[test]
    fn a_downgrade_is_noted_on_the_record() {
        let mut p = planned();
        p.note_downgrade(&"0.11.0".parse().unwrap());
        let noted = record_annotation(&p, keys::DOWNGRADED_FROM);
        assert_eq!(noted, vec![Some("0.11.0".to_string()); 3]);
    }

    #[test]
    fn a_withdrawn_kix_is_noted_on_the_record() {
        let mut p = planned();
        p.note_withdrawn_kix(&"0.10.0+abc".parse().unwrap());
        let noted = record_annotation(&p, keys::WITHDRAWN_KIX);
        assert_eq!(noted, vec![Some("0.10.0".to_string()); 3]);
    }

    /// A definition leaves when every object declaring it is an orphan and
    /// the new build adds none. The definition names the kind over a
    /// reference to it. A definition a remaining object still declares, or a
    /// new object declares, does not leave.
    #[test]
    fn kinds_leave_with_the_last_object_declaring_them() {
        let crd = |name: &str| {
            json!({
                "apiVersion": "apiextensions.k8s.io/v1",
                "kind": "CustomResourceDefinition",
                "metadata": { "name": name },
            })
        };
        let marker = |name: &str, crd: &str| {
            json!({
                "apiVersion": keys::API_VERSION,
                "kind": "PackageInstance",
                "metadata": {
                    "name": name,
                    "namespace": "app",
                    "annotations": {
                        (keys::MODE): "import",
                        (keys::IMPORT_KIND): "CustomResourceDefinition",
                        (keys::IMPORT_API_VERSION): "apiextensions.k8s.io/v1",
                        (keys::IMPORT_NAME): crd,
                        (keys::CRD_KIND): "Widget",
                        (keys::CRD_SERVED_VERSIONS): "v1",
                    },
                },
            })
        };
        let old = vec![
            marker("ref-a", "a.example.com"),
            crd("a.example.com"),
            marker("ref-b", "b.example.com"),
            crd("c.example.com"),
            marker("ref-c", "c.example.com"),
            crd("d.example.com"),
        ];
        let orphans: Vec<ResourceId> = ["ref-a", "ref-b", "ref-c"]
            .iter()
            .map(|n| ResourceId::from_value(&marker(n, "")))
            .chain(
                ["a.example.com", "c.example.com", "d.example.com"]
                    .map(|n| ResourceId::from_value(&crd(n))),
            )
            .collect();
        let added = [marker("ref-d", "d.example.com")];
        let leaving = kinds_leaving(&old, &orphans, added.iter());
        let names: Vec<(&str, &str)> = leaving
            .iter()
            .map(|(rid, crd)| (rid.name.as_str(), crd.as_str()))
            .collect();
        assert_eq!(
            names,
            vec![
                ("a.example.com", "a.example.com"),
                ("ref-b", "b.example.com"),
                ("c.example.com", "c.example.com"),
            ]
        );
        let kept_c: Vec<ResourceId> = orphans
            .iter()
            .filter(|r| r.name != "c.example.com")
            .cloned()
            .collect();
        let leaving = kinds_leaving(&old, &kept_c, std::iter::empty());
        assert!(
            leaving.iter().all(|(_, crd)| crd != "c.example.com"),
            "{leaving:?}"
        );
    }
}
