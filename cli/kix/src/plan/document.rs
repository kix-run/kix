//! The `Plan` document: the one output shape of `kix plan` and `kix diff`.
//!
//! Both commands build a [`Plan`] and hand it to the same renderers, so a
//! consumer (Kix Enterprise, a CI comment, a script) can read either without
//! knowing which ran. `made_by` says how the document was made, and every
//! check the command could not run is [`Checked::NotChecked`] with a reason,
//! never an empty list, so "no conflicts" and "did not look for conflicts"
//! read differently.
//!
//! The JSON Schema of this type is committed at
//! `kix-cli/schema/plan.schema.json`, beside the CLI that prints the
//! document; a test there fails when the type and the file disagree. Set [`SCHEMA_VERSION`] to the day's date when a change is not
//! backward compatible: a field removed or renamed, or a value's meaning
//! changed.

use std::collections::{BTreeMap, HashMap};

use crate::cluster::apply::ChangeAction;
use crate::cluster::data_version::OlderDataVersion;
pub use crate::cluster::kept::NotKept;
use crate::cluster::migrate::{DataFate, DataHeld, DataOutcome, Judged, MigrationPair};
use crate::cluster::scheduler::PrunePolicy;
use crate::eval::store_graph::StoreGraph;
use crate::manifest::diff::{DiffKind, Difference};
use crate::manifest::fixed::Owned;
use crate::manifest::types::ResourceId;
use crate::manifest::{keys, lifecycle};
use schemars::JsonSchema;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::origin::ChangeLabel;
use super::redact::SplitBudget;
use super::{ManifestIndex, PackageChangeDiff, PackageDiff, PackageInfo, Side};

/// Version of the document's shape: the date, `YYYY-MM-DD`, of its last
/// change that was not backward compatible. Readers should refuse a version
/// they do not know.
pub const SCHEMA_VERSION: &str = "2026-11-15";

/// What a deploy of a build would change, or how two things differ.
///
/// Later versions of Kix may add fields. Skip the ones you do not know.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Plan {
    /// The date, `YYYY-MM-DD`, of the document shape's last change that was
    /// not backward compatible.
    pub schema_version: String,
    pub made_by: MadeBy,
    /// The Kix that made the plan.
    pub kix: KixBuild,
    /// The name the build gives the Kix cluster, which its records carry.
    pub cluster: String,
    /// The Kubernetes cluster the plan read: the context and API server
    /// that `kix plan` and `kix deploy` connected to. `null` when the plan
    /// did not connect, as with `--offline` and `kix diff`.
    #[serde(default)]
    pub kubernetes: Option<crate::cluster::binding::Target>,
    /// The build the plan is for: the new side.
    pub build: Build,
    /// The build the plan compares against: the cluster's current
    /// Activation record for `kix plan` (also with `--read-only`), the cached
    /// record under `--offline`, the `--from` build,
    /// or the Activation record in a `--from` snapshot. `null` when there is
    /// none: a first deploy, or a snapshot without a record.
    pub deployed: Option<DeployedBuild>,
    /// The flags that change what the planned deploy writes or deletes.
    /// `null` from `kix diff`, which plans no deploy.
    pub flags: Option<PlanFlags>,
    pub packages: Packages,
    /// [`super::objects::digest`] of `objects`. `kix deploy --plan` refuses
    /// a deploy whose objects have another digest. `null` from `kix diff`.
    pub objects_digest: Option<String>,
    /// Every object the planned deploy writes or deletes. `packages` shows
    /// each of them but the re-applied ones; see [`super::objects`]. `null`
    /// from `kix diff`, which plans no deploy.
    pub objects: Option<Objects>,
    /// The objects a deploy replaces because the build changes a field that
    /// Kubernetes does not let change on a live object. A dry run checks
    /// each new object under a temporary name, so it does not find a clash
    /// with another object of the same name. When the plan compared two
    /// builds, the objects a deploy replaces on a cluster that runs the
    /// older one.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub replaces: Vec<Replaced>,
    /// Objects whose stored data the deploy may move to another version of
    /// their software, which may not be able to go back. The deploy does not
    /// stop on them. `migrations` lists an object known to go back to an
    /// older version, which does stop a deploy. Left out when there are
    /// none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub data_version_changes: Vec<DataVersionChange>,
    /// Objects of the build that are on the cluster although no Kix cluster
    /// deploys them, such as a Namespace made by hand. The deploy applies
    /// the build to each and takes it over. `kix deploy --plan` refuses to
    /// adopt an object this list does not show with the same `uid`. Not
    /// checked when the plan did not read the cluster, or when an older
    /// Kix, which does not list adoptions, made it.
    #[serde(default = "Checked::<Adoption>::by_older_kix")]
    pub adopts: Checked<Adoption>,
    /// Stateful resources the change removes and adds in the same slot,
    /// objects the deploy replaces under their own name with the data they
    /// hold, and objects whose data the deploy takes back to an older
    /// version. A deploy stops on them unless run with
    /// `--accept-migrations`.
    pub migrations: Checked<Migration>,
    /// Fields another field manager owns that the apply would set.
    pub conflicts: Checked<Conflict>,
    /// Writes the apiserver, an admission webhook, or the deploy itself would
    /// refuse, other than ownership conflicts.
    pub admission: Checked<AdmissionRefusal>,
    /// Fields where the live cluster differs from the deployed build. From
    /// `kix plan`, the fields this change touches. From `kix diff` against
    /// the cluster, every field of a drifted object that the new build sets.
    pub drift: Checked<DriftChange>,
    /// How many live objects `kix diff` could not check for drift, because
    /// Kix has no applied hash for them or `managedFields` has no Kix field
    /// records. Left out when there are none.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub drift_unchecked: usize,
    /// Fields the build sets that Kubernetes would not store as sent, from
    /// the dry run of `kix plan`: a field a CRD's schema prunes, or a value
    /// a mutating admission webhook changes. Left out when there are none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub not_kept: Vec<FieldNotKept>,
    /// Live values that are not in the build and that the deploy leaves on
    /// their objects. Left out when there are none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub live_values_kept: Vec<LiveValueKept>,
    /// Objects of the build that are being deleted on the cluster, from the
    /// dry run of `kix plan`. The deploy waits until each is gone, then
    /// creates it again from the build, so the new object keeps nothing
    /// that the old one held. Left out when there are none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub being_deleted: Vec<BeingDeleted>,
    /// Resources that leave the build, and what the deploy does with each.
    pub prune: Checked<PruneEntry>,
    /// Objects the dry run could not check, and why. Their entries in
    /// `packages` come from comparing builds. Empty unless `made_by` is
    /// `dry_run`.
    pub not_checked: Vec<UncheckedObject>,
    /// Whether Pods start, pull their images, and pass their probes. No
    /// preview can tell, so this is always `not_checked`.
    pub readiness: Checked<String>,
    /// The Kix library's warnings for the new build, when the command
    /// evaluated it. A build read from a bundle has none. Left out when
    /// there are none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub warnings: Vec<crate::eval::library_record::LibraryRecord>,
    /// What a deploy with `--only` (`flags.only`) leaves for a later deploy
    /// of the whole build. `packages`, `objects`, and `prune` show only what
    /// this deploy does. Left out for a deploy of the whole build.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub left_alone: Option<LeftAlone>,
    /// The instances that the instances in `flags.only` need, which a
    /// deploy with `--only` applies in full too, sorted. Left out when
    /// there are none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub only_needed: Vec<String>,
    /// Fields where the live cluster differs from the deployed build because
    /// a deploy that did not finish wrote them: the live value is the one
    /// that deploy's build has. They are not drift, and `drift` leaves them
    /// out. Left out when there are none.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub earlier_deploys: Vec<EarlierDeployChange>,
    /// The Kix cluster's deploy lock as the plan read it. `null` when the
    /// plan did not read it: `--offline`, `kix diff`, `kix plan
    /// --read-only`, or an account that may not read it.
    #[serde(default)]
    pub head: Option<PlanHead>,
    /// How many objects the deploy moves to this version of Kix's
    /// bookkeeping, once: it renames their field manager `kix` to the Kix
    /// cluster's own, and removes the two annotations in which an earlier
    /// version recorded which deploys name the object and what it applied.
    /// Left out when there are none.
    #[serde(default, skip_serializing_if = "is_zero")]
    pub metadata_rewrites: usize,
    /// Set when a deploy of this plan by the Kix that made it raises the
    /// minor version of Kix recorded on the cluster. After that deploy, Kix
    /// older than that minor can no longer deploy, roll back, or
    /// garbage-collect the cluster. Left out when the deploy raises
    /// nothing, when the cluster names no Kix, and from `kix diff`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub raises_kix: Option<KixRaise>,
}

/// A deploy that raises the minor version of Kix recorded on the cluster.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct KixRaise {
    /// The Kix that wrote to the cluster last, such as `0.11.2`.
    pub last: String,
    /// When the cluster's current deploy record was deployed (RFC 3339),
    /// when `last` wrote it. `null` when not known.
    #[serde(default)]
    pub last_deployed_at: Option<String>,
    /// The Kix that made the plan, such as `0.12.0`.
    pub running: String,
    /// The oldest minor of Kix that may write to the cluster after the
    /// deploy, such as `0.12`.
    pub oldest_allowed: String,
}

impl From<&crate::cluster::stops::Raise> for KixRaise {
    fn from(r: &crate::cluster::stops::Raise) -> Self {
        KixRaise {
            last: r.last.release(),
            last_deployed_at: r.at.clone(),
            running: r.running.release(),
            oldest_allowed: r.running.minor_text(),
        }
    }
}

/// The deploy lock of a Kix cluster, as a plan read it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PlanHead {
    /// The generation a deploy of this plan binds to. The deploy refuses
    /// when the cluster's generation has moved since, and `kix deploy
    /// --plan` refuses a saved plan of another generation. 0 when the
    /// cluster has no lock object yet.
    pub generation: u64,
    /// The record the lock object names as the one the cluster runs.
    #[serde(default)]
    pub current: Option<String>,
    /// The run that held the lock when the plan read it, or `null`.
    #[serde(default)]
    pub lock: Option<crate::cluster::head::LockView>,
}

/// A field a deploy that did not finish wrote, which differs from the
/// deployed build.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct EarlierDeployChange {
    pub resource: String,
    pub path: String,
    /// The deployed value. Absent when the deployed manifest does not set
    /// the field.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deployed: Option<Value>,
    /// The live value, which the build of `record` has.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live: Option<Value>,
    /// The SHA-256 of the deployed value when `deployed` is a size note, as
    /// [`FieldChange::old_sha256`] is.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deployed_sha256: Option<String>,
    /// The SHA-256 of the live value when `live` is a size note.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_sha256: Option<String>,
    /// The deploy record whose deploy wrote it.
    pub record: String,
    /// `true` when that record is `Partial`, because `kix deploy --only`
    /// applied part of its build. `false` when it is `Failed`, because its
    /// deploy stopped.
    pub partly_deployed: bool,
}

/// The changes of the build that a deploy with `--only` does not make.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct LeftAlone {
    /// Objects of the build outside this deploy that differ from the
    /// cluster's current deploy record, so a deploy of the whole build
    /// would write them. An earlier deploy with `--only` may already have
    /// applied some of them.
    pub writes: usize,
    /// Objects that left the build. This deploy neither deletes them nor
    /// records them as kept.
    pub orphans: usize,
}

impl LeftAlone {
    /// Return the number of changes left for a later deploy.
    pub fn total(&self) -> usize {
        self.writes + self.orphans
    }
}

fn is_zero(n: &usize) -> bool {
    *n == 0
}

/// The build of Kix that made a plan, so the plan can be checked against
/// the Kix that deploys it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct KixBuild {
    /// The Kix version: the crate version, plus the CI run number as build
    /// metadata in a release build (`0.1.0+250`). A local `cargo build`
    /// reports the bare crate version, which does not change with every
    /// commit.
    pub version: String,
    /// The Nix store path the running binary is in, `null` for a binary
    /// outside the store (a `cargo build`). Two binaries with the same store
    /// path are the same build.
    pub store_path: Option<String>,
}

impl KixBuild {
    /// Return the running binary's [`KixBuild`] with `version` (callers pass
    /// the full [`crate::version::running`] version, build metadata included).
    pub fn current(version: &str) -> Self {
        let store_path = std::env::current_exe()
            .and_then(std::fs::canonicalize)
            .ok()
            .and_then(|exe| store_path_of(&exe.to_string_lossy()));
        KixBuild {
            version: version.to_string(),
            store_path,
        }
    }
}

/// Extract `/nix/store/<hash>-<name>` from a path inside the store.
fn store_path_of(path: &str) -> Option<String> {
    let rest = path.strip_prefix("/nix/store/")?;
    let entry = rest.split('/').next().filter(|e| !e.is_empty())?;
    Some(format!("/nix/store/{entry}"))
}

/// A cluster build.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Build {
    /// The build's store path, the path a deploy records in the
    /// Activation record's `built-via` annotation. It locates the build. It does not identify the
    /// content: two machines can build the same manifests at different
    /// paths.
    pub store_path: String,
    /// The `identity-hash` annotation of the build's Activation record, a hash
    /// of every rendered manifest and what is upstream of it. Two builds with
    /// the same identity hash deploy the same objects. `null` only for a
    /// build without an Activation record.
    pub identity_hash: Option<String>,
}

impl Build {
    pub fn of(graph: &StoreGraph) -> Self {
        let record = graph
            .resources
            .values()
            .map(|node| &node.manifest)
            .find(|m| lifecycle::is_record(m));
        Build {
            store_path: graph.built_via.to_string_lossy().into_owned(),
            identity_hash: record
                .and_then(|r| keys::get(r, keys::IDENTITY_HASH))
                .map(str::to_string),
        }
    }
}

/// The build a cluster runs, as its Activation record names it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct DeployedBuild {
    /// The Activation record's name.
    pub activation: String,
    /// The record's `identity-hash` annotation, as [`Build::identity_hash`].
    pub identity_hash: Option<String>,
    /// The record's `built-via` annotation, when it has one.
    pub store_path: Option<String>,
}

impl DeployedBuild {
    /// Build a [`DeployedBuild`] from an Activation record's manifest, or
    /// return `None` when it has no name.
    pub fn of_record(record: &Value) -> Option<Self> {
        Some(DeployedBuild {
            activation: record.pointer("/metadata/name")?.as_str()?.to_string(),
            identity_hash: keys::get(record, keys::IDENTITY_HASH).map(str::to_string),
            store_path: keys::get(record, keys::BUILT_VIA).map(str::to_string),
        })
    }

    /// Build a [`DeployedBuild`] from the Activation record in `manifests`, if
    /// present.
    pub fn of_manifests<'a>(manifests: impl IntoIterator<Item = &'a Value>) -> Option<Self> {
        manifests
            .into_iter()
            .find(|m| lifecycle::is_record(m))
            .and_then(Self::of_record)
    }
}

/// The planning flags of `kix plan` and `kix deploy`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct PlanFlags {
    /// What the deploy does with orphans: `delete` with `--prune`, `skip`
    /// with `--skip-orphan-check`, and `warn_only` otherwise.
    #[serde(with = "prune_field")]
    #[schemars(with = "PruneField")]
    pub prune: PrunePolicy,
    pub reconcile: bool,
    pub force_conflicts: bool,
    pub accept_migrations: bool,
    /// `--operator-removed`: no Kix operator runs for the Kix cluster, so
    /// the deploy takes back the records an older operator was handed.
    /// Left out when not set.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub operator_removed: bool,
    /// `--prune-first`: the deploy deletes the orphans before it applies
    /// anything, instead of after every apply. Only with `prune: delete`.
    /// Left out when not set.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub prune_first: bool,
    /// The instances (`namespace/instance`) that `--only` names, sorted. The
    /// deploy applies them and what they depend on, and leaves the rest of
    /// the build for a later deploy. Left out when the deploy applies the
    /// whole build.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub only: Vec<String>,
}

impl PlanFlags {
    /// Return `names` as [`PlanFlags::only`] holds them: sorted, each once.
    pub fn only_of(names: &[String]) -> Vec<String> {
        let mut only = names.to_vec();
        only.sort();
        only.dedup();
        only
    }

    /// Return the [`PrunePolicy`] that the CLI flags `--prune` and
    /// `--skip-orphan-check` ask for. The CLI refuses both together.
    pub fn prune_policy_of(prune: bool, skip_orphan_check: bool) -> PrunePolicy {
        match (prune, skip_orphan_check) {
            (true, _) => PrunePolicy::Delete,
            (false, true) => PrunePolicy::Skip,
            (false, false) => PrunePolicy::WarnOnly,
        }
    }

    /// Return the CLI flag that asks for `policy`, or `None` for the default.
    pub fn prune_flag(policy: PrunePolicy) -> Option<&'static str> {
        match policy {
            PrunePolicy::Delete => Some("--prune"),
            PrunePolicy::Skip => Some("--skip-orphan-check"),
            PrunePolicy::WarnOnly => None,
        }
    }
}

// The JSON of `PlanFlags::prune`, which a saved plan file keeps. The
// scheduler's `PrunePolicy` maps to it in `prune_field`, so a change to the
// scheduler cannot change the file format without a change here. Its doc
// comment is the schema's description.

/// Policy for handling orphaned resources after all plan nodes terminate.
/// A saved plan records it as `flags.prune`.
#[derive(Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
#[schemars(rename = "PrunePolicy")]
enum PruneField {
    /// Do not look for orphans at all (`--skip-orphan-check`).
    Skip,
    /// Report orphans and keep them, recorded on the new Activation for a
    /// later `--prune` or `kix gc` (the default).
    WarnOnly,
    /// Delete orphans in reverse-topological order (`--prune`).
    Delete,
}

mod prune_field {
    use super::{PruneField, PrunePolicy};
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    pub fn serialize<S: Serializer>(policy: &PrunePolicy, s: S) -> Result<S::Ok, S::Error> {
        match policy {
            PrunePolicy::Skip => PruneField::Skip,
            PrunePolicy::WarnOnly => PruneField::WarnOnly,
            PrunePolicy::Delete => PruneField::Delete,
        }
        .serialize(s)
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(d: D) -> Result<PrunePolicy, D::Error> {
        Ok(match PruneField::deserialize(d)? {
            PruneField::Skip => PrunePolicy::Skip,
            PruneField::WarnOnly => PrunePolicy::WarnOnly,
            PruneField::Delete => PrunePolicy::Delete,
        })
    }
}

/// How a [`Plan`] was made, which bounds what it can know.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum MadeBy {
    /// `kix plan`: the deploy pipeline ran as a server-side dry run, so field
    /// changes are what the apiserver says each write would produce.
    DryRun,
    /// `kix plan --read-only` against the live cluster, or `kix diff`
    /// against a snapshot: a read-only comparison with the Kix-owned view.
    LiveRead,
    /// Two builds compared, with no cluster access.
    Builds,
}

/// The result of one check, or why it did not run.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "status", rename_all = "snake_case")]
pub enum Checked<T> {
    /// The check ran; `items` is what it found, possibly nothing.
    Checked { items: Vec<T> },
    /// The check did not run.
    NotChecked { reason: NotCheckedReason },
}

impl<T> Checked<T> {
    pub fn items(&self) -> &[T] {
        match self {
            Checked::Checked { items } => items,
            Checked::NotChecked { .. } => &[],
        }
    }

    pub fn not_checked(reason: NotCheckedReason) -> Self {
        Checked::NotChecked { reason }
    }

    pub fn found(items: Vec<T>) -> Self {
        Checked::Checked { items }
    }

    /// Return the result of a check that the Kix which made the plan does
    /// not make: the value of a section a plan file from an older Kix
    /// lacks.
    pub fn by_older_kix() -> Self {
        Checked::not_checked(NotCheckedReason::OlderKix)
    }
}

/// Why a check did not run, so a reader knows how to get it.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum NotCheckedReason {
    /// Two builds were compared and no cluster was read. `kix plan` against
    /// the cluster checks it.
    BuildsOnly,
    /// A read-only comparison cannot see it: it shows only on the write
    /// path. `kix plan` checks it.
    ReadOnly,
    /// The deployed build's manifests are not on this machine, so a change
    /// the commit makes cannot be told apart from drift.
    DeployedBuildUnavailable,
    /// No preview can tell.
    NotPreviewable,
    /// The Kix that made the plan does not make this check. A plan saved
    /// by this Kix does.
    OlderKix,
}

/// The package-grouped changes, as `kix diff -o json` has always printed
/// them under `packages`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Packages {
    pub added: Vec<PackageEntry>,
    pub removed: Vec<PackageEntry>,
    pub changed: Vec<ChangedPackage>,
    /// Resources outside any package (Namespaces, CRDs, and cluster-scoped
    /// bundles) that differ. Keyed `_cluster`.
    pub cluster_level: Option<ChangedPackage>,
    /// The deploy record's name, old to new. `None` when both sides name the
    /// same record.
    pub activation: Option<ActivationChange>,
    pub unchanged: usize,
    pub summary: Summary,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct PackageEntry {
    /// `namespace/name`.
    pub key: String,
    pub version: Option<String>,
    /// Every resource of the package, including `kept_resources`.
    pub resources: usize,
    /// For a removed package, the resources that stay on the cluster.
    pub kept_resources: Vec<String>,
    /// At `--detail manifests`: the new manifest of each resource of an
    /// added package, or the old manifest of each resource a removed
    /// package deletes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub manifests: Option<BTreeMap<String, ManifestSides>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct ChangedPackage {
    pub key: String,
    pub old_version: Option<String>,
    pub new_version: Option<String>,
    pub added_resources: Vec<String>,
    pub removed_resources: Vec<String>,
    /// Resources that left the build that no prune deletes: Namespaces,
    /// CRDs, and objects another Kix cluster's current build contains.
    pub kept_resources: Vec<String>,
    pub modified_resources: Vec<ModifiedResource>,
    /// Resources whose only change is a dependency's propagated hash.
    pub dep_affected_resources: Vec<String>,
    /// At `--detail manifests`: the old and new manifest of each modified,
    /// added, and removed resource. Kept resources are left out.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub manifests: Option<BTreeMap<String, ManifestSides>>,
}

/// One resource's manifest on each side, hidden as a [`FieldChange`] value
/// is. A manifest over [`super::MAX_SHOWN_MANIFEST_BYTES`] reads
/// `"(N bytes, not shown)"`. `kix plan` shows the live object and the
/// dry-run result of each object the apiserver answered for.
/// The old side of an object whose old content Kix did not record reads
/// [`super::OLD_NOT_RECORDED`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct ManifestSides {
    /// Absent when the resource does not exist on the old side.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub old: Option<Value>,
    /// Absent when the resource does not exist on the new side.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new: Option<Value>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct ModifiedResource {
    pub resource: String,
    /// How many fields differ. A large value listed as several `changes`
    /// counts once.
    pub diff_count: usize,
    /// Each field change, at `--detail fields` and `--detail manifests`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub changes: Option<Vec<FieldChange>>,
}

/// One field change, old to new. A secret value reads
/// [`super::SECRET_NOT_SHOWN`], or [`super::SECRET_CHANGED_NOT_SHOWN`] on the
/// new side when the old side differs. An object, or a list added or
/// removed whole, over [`super::MAX_SHOWN_VALUE_BYTES`] is listed as one
/// change per member that differs, so the path of a change can be below the path the diff found.
/// A value still over the limit reads `"(N bytes, not shown)"`, with its
/// hash in `old_sha256` or `new_sha256`.
/// A live value that no build sets reads
/// [`crate::cluster::owned_view::LIVE_VALUE_NOT_SHOWN`], or
/// [`crate::cluster::owned_view::LIVE_VALUE_CHANGED_NOT_SHOWN`] on the new side
/// when the old side differs.
/// An object whose old content Kix did not record has one change, at `$`,
/// whose old side reads [`super::OLD_NOT_RECORDED`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct FieldChange {
    pub path: String,
    pub change: ChangeKind,
    /// Absent when the old side has no value.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub old: Option<Value>,
    /// Absent when the new side has no value.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new: Option<Value>,
    /// The SHA-256 of the old value when `old` is a size note, in lowercase
    /// hex, of the value in the JSON Canonicalization Scheme (RFC 8785).
    /// Absent when the value is shown, and for a Secret.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub old_sha256: Option<String>,
    /// The SHA-256 of the new value when `new` is a size note, as
    /// `old_sha256` is.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub new_sha256: Option<String>,
    /// What made the change. Absent when the deployed build was not
    /// available to compare with.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub labels: Option<Vec<ChangeLabel>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum ChangeKind {
    Added,
    Removed,
    Changed,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct ActivationChange {
    pub old: Option<String>,
    pub new: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Summary {
    pub added: usize,
    pub removed: usize,
    pub changed: usize,
    pub unchanged: usize,
    /// How many objects the deploy replaces ([`Plan::replaces`]). The other
    /// counts are of packages, and a package with a replaced object is among
    /// `changed`.
    #[serde(default)]
    pub replaced: usize,
    /// How many objects the prune deletes that hold data whose data goes
    /// with them ([`Plan::deletes_data`]). Zero when the plan did not judge
    /// the prune.
    #[serde(default)]
    pub deleted_with_data: usize,
}

/// The objects a deploy writes and deletes, each list sorted.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Objects {
    pub writes: Vec<ObjectWrite>,
    pub deletes: Vec<ObjectDelete>,
}

/// An object the deploy applies, or may create again (an unchanged Job under
/// the rerun rule, [`WriteChange::IfLastRunFailed`]).
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema)]
pub struct ObjectWrite {
    pub kind: String,
    /// `_cluster` for a manifest that gives no namespace.
    pub namespace: String,
    pub name: String,
    /// The hash part of the store path of the build file the object is made
    /// from, which is also its identity hash annotation.
    pub store_hash: String,
    /// The `namespace/instance` of the package `packages` lists the object
    /// under, or `_cluster` for an object no package owns and for the
    /// Activation record.
    pub package: String,
    pub change: WriteChange,
    /// The API group. Left out for the core group, so a plan written before
    /// the field existed reads as the core group.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub group: String,
    /// Why the deploy writes an object whose build file did not change, or
    /// that a deploy with failures left behind. Left out for a change the
    /// new build makes, and for a plan that compared builds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<WriteReason>,
    /// Whether the deploy deletes the live object and creates it again,
    /// because the build changes a field Kubernetes does not let change on
    /// a live object. A Job that runs again is not counted here. Left out
    /// when false.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub replaced: bool,
}

/// An object the deploy deletes, waits to be gone, and creates again,
/// because the build changes a field that Kubernetes does not let change on
/// a live object.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema)]
pub struct Replaced {
    pub resource: String,
    /// The fields the build changes, such as `spec.selector`.
    pub fields: Vec<String>,
    /// What the replace does to the pods and volume claims the object owns.
    /// `none` for a kind that owns neither.
    pub owned: Owned,
    /// Whether the replace deletes data the object holds. A deploy stops on
    /// such a replace unless run with `--accept-migrations`, and
    /// `migrations` lists it.
    pub loses_data: bool,
    /// Whether the volume claims that exist stay as they are although the
    /// build changes the claims the object describes.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub claims_unchanged: bool,
    /// The fields of the new object that the check before the delete left
    /// out, because only one object may hold them at a time and the old
    /// object still held them, such as `spec.ports.*.nodePort`. Kubernetes
    /// first checks them when the deploy creates the new object.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub held_fields: Vec<String>,
}

impl Replaced {
    /// Return the objects `actions` replace for a fixed field, sorted. A Job
    /// that runs again is not one of them.
    pub fn of_changes<'a>(actions: impl IntoIterator<Item = &'a ChangeAction>) -> Vec<Replaced> {
        let mut out: Vec<Replaced> = actions
            .into_iter()
            .filter_map(|action| {
                let ChangeAction::Replace(manifest, reason) = action else {
                    return None;
                };
                let change = reason.fixed()?;
                Some(Replaced {
                    resource: ResourceId::from_value(manifest).display_id(),
                    fields: change.fields.clone(),
                    owned: change.owned,
                    loses_data: change.loses_data,
                    claims_unchanged: change.claims_unchanged,
                    held_fields: crate::manifest::fixed::FixedFields::held_by(manifest),
                })
            })
            .collect();
        out.sort();
        out
    }
}

/// An object that the build gives a newer data version (`dataVersion` in its
/// package) than it has now, or a changed object with a data version on only
/// one side. `from` and `to` are never both `null`.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema)]
pub struct DataVersionChange {
    pub resource: String,
    /// The `namespace/instance` of the package instance that owns the
    /// object, or the object's namespace and name when none does.
    pub instance: String,
    /// The data version of the object before the deploy. `null` when the
    /// object has none, because the build that made it did not set one.
    pub from: Option<String>,
    /// The data version the build gives the object. `null` when the build
    /// names none, so it may run older software than `from`.
    pub to: Option<String>,
}

/// An object of the build that is on the cluster and that no Kix cluster
/// deploys: no deployment record of any Kix cluster on the Kubernetes
/// cluster names it, and this Kix cluster's field manager has not applied
/// it. The deploy applies the build to it and takes it over. Fields that the
/// tool that installed it set (Helm, `kubectl apply`, Flux, or Argo CD) and
/// that the build does not set are removed, and `removes` lists them. Fields
/// of any other field manager keep their values and their manager. A field
/// the build sets to another value than the one a manager holds is a
/// conflict, which `conflicts` lists.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema)]
pub struct Adoption {
    pub kind: String,
    /// `_cluster` for a cluster-scoped object.
    pub namespace: String,
    pub name: String,
    /// The API group. Left out for the core group.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub group: String,
    /// The live object's `metadata.uid`. An object deleted and made again
    /// under the same name has another.
    pub uid: String,
    /// The field managers that hold fields of the live object, such as
    /// `kubectl-create`, sorted. They name the tool that made or changed
    /// it.
    pub managers: Vec<String>,
    /// The fields the deploy removes from the object, sorted by path and
    /// without their values. `null` when no dry run asked the API server, and then the
    /// deploy removes none.
    #[serde(default)]
    pub removes: Option<Vec<RemovedField>>,
}

/// A field that a deploy removes from an object it adopts.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema)]
pub struct RemovedField {
    /// The field's path, such as `$.spec.template.spec.containers[old]`.
    pub path: String,
    /// The field managers that own the field on the live object, such as
    /// `helm`.
    pub managers: Vec<String>,
    /// Whether Kubernetes gives the field its default instead, and that is
    /// another value than the live one. Left out when the field is gone.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub defaulted: bool,
}

impl Adoption {
    /// Return the values of a Secret or ConfigMap that the deploy removes.
    /// Such a value can exist nowhere else, for example a password that a
    /// chart generated once.
    pub fn lost_values(&self) -> Vec<&RemovedField> {
        let holds_values =
            self.group.is_empty() && matches!(self.kind.as_str(), "Secret" | "ConfigMap");
        self.removes
            .iter()
            .flatten()
            .filter(|f| holds_values && f.is_value())
            .collect()
    }

    /// Return the id of the object adopted.
    pub fn resource_id(&self) -> ResourceId {
        ResourceId {
            group: self.group.clone(),
            kind: self.kind.clone(),
            namespace: self.namespace.clone(),
            name: self.name.clone(),
        }
    }
}

impl RemovedField {
    /// Return whether the field is a key of a Secret or ConfigMap, or all of
    /// its keys.
    fn is_value(&self) -> bool {
        ["$.data", "$.binaryData"].iter().any(|keys| {
            self.path
                .strip_prefix(keys)
                .is_some_and(|rest| rest.is_empty() || rest.starts_with(['.', '[']))
        })
    }
}

/// Why a deploy writes an object, beyond the change its build makes. Kix
/// decides this from the live object and the cluster's deployment records.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum WriteReason {
    /// The live object is what a deploy that stopped (`Failed`) or that
    /// `kix deploy --only` left partly deployed (`Partial`) applied.
    AppliedByRecord { record: String },
    /// The cluster's current deploy finished with failures (`Degraded`) and
    /// did not reach this object.
    LeftByDegraded { record: String },
    /// The live object matches the build, but Kix has no record of what it
    /// applied. The deploy applies it again and records that.
    AppliedHashMissing,
    /// Fields Kix applied changed on the cluster. The deploy applies the
    /// build again and takes those fields back from the field managers that
    /// changed them, which `changed_by` names. Empty when Kubernetes
    /// recorded no other owner.
    RevertsDrift { changed_by: Vec<DriftOwner> },
    /// Fields Kix applied are owned by another Kix cluster's field manager,
    /// or by the manager `kix` an older Kix applies under, which
    /// `changed_by` names. The deploy applies the build without force: when
    /// the values agree it adds this Kix cluster's own entry, and when they
    /// differ Kubernetes refuses it and the deploy stops.
    HeldByOtherCluster { changed_by: Vec<DriftOwner> },
    /// A deploy of this Kix cluster that did not finish may have written the
    /// object: the stopped deploy `record` lists it, and Kix has no record
    /// of what that deploy applied. The deploy applies the build again.
    UnfinishedDeploy { record: String },
}

/// A field manager other than Kix that owns fields Kix applied.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema)]
pub struct DriftOwner {
    pub manager: String,
    /// The fields, such as `spec.replicas`.
    pub fields: Vec<String>,
}

impl DriftOwner {
    /// Return the managers that `report` finds own fields Kix no longer
    /// owns, with those fields, sorted by manager.
    pub(crate) fn of_report(report: &crate::cluster::drift::DriftReport) -> Vec<DriftOwner> {
        let crate::cluster::drift::DriftVerdict::Drifted { foreign, .. } = &report.verdict else {
            return Vec::new();
        };
        let mut owners: Vec<DriftOwner> = foreign
            .iter()
            .filter(|o| !o.unshared_paths.is_empty())
            .map(|o| DriftOwner {
                manager: o.manager.clone(),
                fields: o.unshared_paths.clone(),
            })
            .collect();
        owners.sort();
        owners
    }
}

impl ObjectWrite {
    /// Return the id of the object written.
    pub fn resource_id(&self) -> ResourceId {
        ResourceId {
            group: self.group.clone(),
            kind: self.kind.clone(),
            namespace: self.namespace.clone(),
            name: self.name.clone(),
        }
    }
}

/// How `packages` shows a write.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema,
)]
#[serde(rename_all = "snake_case")]
pub enum WriteChange {
    /// In an added package, or added to a changed one.
    Added,
    /// Modified.
    Modified,
    /// Changed only in a dependency's propagated hash.
    DepAffected,
    /// Not shown in `packages`: the deployed build, or a deploy of this
    /// cluster that stopped part way, already holds this file for the
    /// object. `--reconcile` writes such objects again, as does a deploy that
    /// repairs what a stopped deploy changed.
    Reapplied,
    /// An unchanged Job under the rerun rule. The deploy reads its last run
    /// and creates it again only if that run failed, so the plan cannot
    /// count it as a write.
    IfLastRunFailed,
}

impl WriteChange {
    /// Return whether the deploy writes the object whatever it finds on the
    /// cluster.
    pub fn certain(self) -> bool {
        self != WriteChange::IfLastRunFailed
    }
}

/// An object the deploy's prune deletes.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, JsonSchema)]
pub struct ObjectDelete {
    pub kind: String,
    pub namespace: String,
    pub name: String,
    /// The API group. Left out for the core group, so a plan written before
    /// the field existed reads as the core group.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub group: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Migration {
    /// `namespace/instance`.
    pub slot: String,
    pub source: String,
    pub target: String,
    pub reason: String,
    /// The fields whose change makes the deploy delete the object and
    /// create it again under the same name, which deletes the data it
    /// holds. `source` and `target` are then the same object. Left out for
    /// a workload that the build gives another name, and with `older_data`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub replaced: Vec<String>,
    /// The two versions when the build sets an older data version on an
    /// object (its `data-version` annotation) than it has now. `source` and `target` are then the
    /// same object, which keeps its data. The older version of the software
    /// may fail to open that data, or damage it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub older_data: Option<OlderDataVersion>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct Conflict {
    pub resource: String,
    pub owners: Vec<ConflictOwner>,
    /// The apiserver's message.
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct ConflictOwner {
    pub manager: String,
    pub fields: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct AdmissionRefusal {
    pub resource: String,
    pub reason: RefusalReason,
    /// The admission webhook or ValidatingAdmissionPolicy that answered,
    /// when one did.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub webhook: Option<String>,
    pub message: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum RefusalReason {
    /// An admission webhook denied the write.
    WebhookDenied,
    /// A ValidatingAdmissionPolicy denied the write; `webhook` names the
    /// policy.
    PolicyDenied,
    /// The object fails validation: schema or a CRD's rules.
    Invalid,
    /// A changed field cannot be modified; the object must be deleted and
    /// created again.
    ImmutableField,
    /// RBAC or an admission plugin forbids the write.
    Forbidden,
    /// The namespace does not exist and the build does not create it.
    NamespaceMissing,
    /// The apiserver does not serve the kind and the build has no CRD for it.
    UnknownKind,
    /// A SOPS Secret could not be decrypted.
    Decryption,
    /// The deploy refuses it before sending, or the apiserver gave another
    /// error.
    Other,
    /// The apiserver could not reach the Service behind an admission
    /// webhook, so the webhook did not answer. This deploy does not write
    /// that Service or the package that serves it.
    WebhookUnreachable,
    /// A SOPS file has a top-level value that is a map, a list, or null, so
    /// Kix cannot make the Secret's keys from it.
    SopsNotFlat,
    /// Another Kix cluster applies the object and owns fields this build
    /// sets to other values. The message names that Kix cluster and the
    /// fields.
    KixClusterConflict,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct DriftChange {
    pub resource: String,
    /// The field, or `$` for an object whose fields Kix applied changed
    /// although Kubernetes recorded no other owner for any of them.
    pub path: String,
    /// The deployed value. Absent when the deployed manifest does not set
    /// the field or is not on this machine.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deployed: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live: Option<Value>,
    /// The SHA-256 of the deployed value when `deployed` is a size note, as
    /// [`FieldChange::old_sha256`] is.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deployed_sha256: Option<String>,
    /// The SHA-256 of the live value when `live` is a size note.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_sha256: Option<String>,
    /// Field managers other than Kix that own the field live. Empty when
    /// Kubernetes recorded no other owner.
    pub managers: Vec<String>,
    /// The deploy applies this object and puts the deployed value back.
    /// False when it leaves the object alone, because the fields Kix owns on
    /// it still match what Kix last applied.
    pub reverted: bool,
}

/// A field the build sets that Kubernetes would not store as sent. A Secret
/// value reads [`super::SECRET_NOT_SHOWN`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct FieldNotKept {
    pub resource: String,
    pub path: String,
    pub change: NotKept,
    /// The value the build sets.
    pub sent: Value,
    /// The value Kubernetes would store. Absent when it drops the field.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stored: Option<Value>,
}

/// A value on a live object that no build sets and that the deploy leaves
/// there: an environment variable, a `command` or `args` item, or a ConfigMap
/// key. The plan names it and does not show it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
pub struct LiveValueKept {
    pub resource: String,
    pub path: String,
}

/// An object of the build that is being deleted on the cluster. The deploy
/// waits until it is gone, then creates it again.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct BeingDeleted {
    pub resource: String,
    /// The object's `metadata.deletionTimestamp`.
    pub since: String,
    /// The finalizers the delete waits for. Empty when none are left.
    pub finalizers: Vec<String>,
    /// Whether the object may hold data, such as a PersistentVolumeClaim or
    /// a database custom resource. The new object starts without it.
    pub holds_data: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct PruneEntry {
    pub resource: String,
    pub fate: PruneFate,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
    /// The finalizers on the object, which a delete waits for. Absent when
    /// the object has none or the plan did not read it.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub finalizers: Vec<String>,
    /// The object's `metadata.deletionTimestamp` when it is already being
    /// deleted. The deploy does not delete it again, and waits for it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deleting_since: Option<String>,
    /// The workloads that the object's kind names as its controller
    /// (`controller` on `scope.mkCRD`), which remove its finalizers. Listed
    /// only when the delete waits for a finalizer.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub controllers: Vec<PruneController>,
    /// For a CustomResourceDefinition, or a reference to one, that leaves the
    /// build with nothing else in the build declaring its kind: the objects
    /// of that kind on the cluster that this prune does not delete.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub left_behind: Option<LeftBehind>,
    /// Whether the object is an import marker: a PackageInstance that an
    /// older Kix applied for an object it does not own. Kix no longer
    /// applies markers, so `kix gc` deletes each one a deploy keeps.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub import_marker: bool,
    /// Whether the object may hold data, so deleting it may delete that
    /// data: its holds-data annotation says so, or it has none and declares
    /// storage or is a custom resource.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub holds_data: bool,
    /// Whether `holds_data` is true only because nothing says otherwise: the
    /// object is a custom resource with no holds-data annotation that
    /// declares no storage.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub holds_data_not_declared: bool,
    /// What Kix knows about the data the object holds, and what deleting it
    /// does to that data. `holds_data` and `holds_data_not_declared` say
    /// the same in less detail.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<DataJudgement>,
}

/// What Kix knows about the data an object it deletes holds.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct DataJudgement {
    pub answer: DataAnswer,
    /// Why Kix gives this answer.
    pub why: String,
    /// What happens to the data when the object is deleted. Absent when the
    /// object holds none or Kix cannot tell.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outcome: Option<DataOutcome>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum DataAnswer {
    Yes,
    No,
    /// Kix cannot tell; `why` says what it is missing.
    NotKnown,
}

impl DataJudgement {
    /// Return the judgement for `judged`, with what deleting the object does
    /// to its data when `volume` or the Kix library's record says.
    pub fn of(judged: &Judged, volume: Option<&crate::cluster::migrate::ClaimVolume>) -> Self {
        DataJudgement {
            answer: match judged.held {
                DataHeld::No => DataAnswer::No,
                DataHeld::Yes => DataAnswer::Yes,
                DataHeld::NotDeclared | DataHeld::NotRead => DataAnswer::NotKnown,
            },
            why: judged.held.why().to_string(),
            outcome: crate::cluster::migrate::data_outcome(judged, volume),
        }
    }

    /// Return whether deleting the object deletes data, or may: it holds
    /// data or Kix cannot tell, and nothing says the data stays.
    pub fn deletes_data(&self) -> bool {
        self.answer != DataAnswer::No
            && self
                .outcome
                .as_ref()
                .is_none_or(|o| o.fate == DataFate::Deleted)
    }
}

/// The objects of a kind that stay on the cluster after the definition of
/// the kind leaves the build. Kix did not create them, or keeps them for
/// another reason, so the prune does not delete them. Once the package
/// that handled the kind is gone, nothing removes their finalizers or
/// cleans up what they made outside the cluster.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct LeftBehind {
    /// The kind, as `Kind.group`.
    pub kind: String,
    /// How many objects of the kind stay.
    pub count: usize,
    /// How many of them have finalizers.
    #[serde(default)]
    pub with_finalizers: usize,
    /// The first [`LEFT_BEHIND_LISTED`] of them, objects with finalizers
    /// first.
    pub objects: Vec<LeftObject>,
}

/// How many objects a [`LeftBehind`] names.
pub const LEFT_BEHIND_LISTED: usize = 20;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct LeftObject {
    pub resource: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub finalizers: Vec<String>,
}

impl PruneEntry {
    /// Return an entry with nothing read from the live object.
    pub fn new(resource: String, fate: PruneFate, detail: Option<String>) -> Self {
        PruneEntry {
            resource,
            fate,
            detail,
            finalizers: Vec::new(),
            deleting_since: None,
            controllers: Vec::new(),
            left_behind: None,
            import_marker: false,
            holds_data: false,
            holds_data_not_declared: false,
            data: None,
        }
    }

    /// Return what the entry says about the object holding data.
    pub fn data_held(&self) -> DataHeld {
        match (self.holds_data, self.holds_data_not_declared) {
            (false, _) => DataHeld::No,
            (true, false) => DataHeld::Yes,
            (true, true) => DataHeld::NotDeclared,
        }
    }

    /// Record what is known about the object's data.
    pub fn set_data(&mut self, data: DataJudgement) {
        self.holds_data = data.answer != DataAnswer::No;
        self.holds_data_not_declared = data.answer == DataAnswer::NotKnown;
        self.data = Some(data);
    }

    /// Return whether the run deletes the object: `--prune` deletes it,
    /// whether or not the dry run checked the delete.
    pub fn deleted(&self) -> bool {
        matches!(self.fate, PruneFate::Delete | PruneFate::DeleteNotChecked)
    }

    /// Return whether the run deletes the object and, with it, data it
    /// holds or may hold ([`DataJudgement::deletes_data`]).
    pub fn deletes_data(&self) -> bool {
        self.deleted() && self.data.as_ref().is_some_and(DataJudgement::deletes_data)
    }
}

/// A controller of an object the prune deletes, and what the plan found when
/// it read it.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct PruneController {
    pub resource: String,
    pub state: PruneControllerState,
    /// Why it is not ready, or why Kix could not read it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub detail: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum PruneControllerState {
    /// Ready, with at least one ready pod.
    Ready,
    /// On the cluster and not ready, or scaled to no ready pod.
    NotReady,
    /// Not on the cluster.
    Missing,
    /// Kix could not read it.
    Unread,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum PruneFate {
    /// Deleted (`--prune`); the dry-run delete was accepted.
    Delete,
    /// `--prune` deletes it, and no dry run tried the delete: the plan did
    /// not read the cluster, or the dry run stopped before its prune.
    DeleteNotChecked,
    /// `--prune` would delete it, but the dry-run delete was refused.
    DeleteRefused,
    /// Kept by a deploy without `--prune`, and recorded on the new
    /// activation for a later `--prune` or `kix gc`.
    KeptWarnOnly,
    /// Kept by `--skip-orphan-check`.
    KeptSkipped,
    /// A Namespace or CRD: never deleted automatically.
    KeptNeverPruned,
    /// Its package set `whenRemoved = "keep"` on it: never deleted
    /// automatically.
    KeptDeclared,
    /// Another Kix cluster's current build contains it.
    KeptShared,
    /// It changed since it was read; the next prune checks it again.
    KeptChanged,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize, JsonSchema)]
pub struct UncheckedObject {
    pub resource: String,
    pub reason: UncheckedReason,
    /// The Namespace, CustomResourceDefinition, or Service whose change by
    /// this deploy makes the answer not final, when Kix knows which.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub because: Option<String>,
    pub detail: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum UncheckedReason {
    /// Its kind comes from a CRD this deploy creates.
    CrdCreatedByThisDeploy,
    /// Its kind is one of Kix's own. The build does not carry its CRD, and
    /// Kix installs that CRD when the deploy takes its lock.
    CrdInstalledByKix,
    /// Its kind comes from a CRD that is not on the cluster, and the build
    /// declares it installed outside Kix with an import marker. Kix does
    /// not create it, and the deploy waits for something else to install
    /// it, such as an operator in the build or another tool.
    CrdInstalledOutsideKix,
    /// Its kind's CRD is changed by this deploy, and the dry run checked
    /// the object against the CRD on the cluster now.
    CrdChangedByThisDeploy,
    /// Its namespace is created by this deploy.
    NamespaceCreatedByThisDeploy,
    /// An admission webhook that would be called does not support dry run.
    WebhookNoDryRun,
    /// The engine never reached the object, for example because the dry run
    /// was cancelled. A refused dependency does not cause this: a dry run
    /// still tries the dependents of a refused object.
    DependencyNotChecked,
    /// An admission webhook that would be called could not reach its
    /// Service, and this deploy writes that Service or another object of
    /// the package that owns it.
    WebhookBackendWrittenByThisDeploy,
}

/// How much the `packages` section says about each change.
#[derive(Clone, Copy)]
pub enum Detail<'a> {
    /// Which resources change, and `diff_count` for each modified one.
    Plain,
    /// Also `changes`: each modified resource's field changes.
    Fields,
    /// Also `manifests` on each package entry.
    Manifests(&'a ManifestIndex<'a>),
}

impl Plan {
    /// Construct a [`Plan`] made by `kix`, with all cluster checks except
    /// migrations marked not checked for `reason`.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        kix: KixBuild,
        made_by: MadeBy,
        cluster: &str,
        build: Build,
        packages: &PackageDiff,
        detail: Detail,
        migrations: &[MigrationPair],
        reason: NotCheckedReason,
    ) -> Plan {
        Plan {
            schema_version: SCHEMA_VERSION.to_string(),
            made_by,
            kix,
            cluster: cluster.to_string(),
            kubernetes: None,
            build,
            deployed: None,
            flags: None,
            packages: Packages::of(packages, detail),
            objects_digest: None,
            objects: None,
            replaces: packages.replaces.clone(),
            data_version_changes: packages.data_version_changes.clone(),
            adopts: Checked::not_checked(reason),
            migrations: Checked::found(migrations.iter().map(Migration::from).collect()),
            conflicts: Checked::not_checked(reason),
            admission: Checked::not_checked(reason),
            drift: Checked::not_checked(reason),
            drift_unchecked: 0,
            not_kept: Vec::new(),
            live_values_kept: Vec::new(),
            being_deleted: Vec::new(),
            prune: Checked::not_checked(reason),
            not_checked: Vec::new(),
            readiness: Checked::not_checked(NotCheckedReason::NotPreviewable),
            warnings: Vec::new(),
            left_alone: None,
            only_needed: Vec::new(),
            earlier_deploys: Vec::new(),
            head: None,
            metadata_rewrites: 0,
            raises_kix: None,
        }
    }

    /// Return true when a deploy would change or stop on anything, including a
    /// prune delete.
    pub fn has_changes(&self) -> bool {
        let p = &self.packages;
        !p.added.is_empty()
            || !p.removed.is_empty()
            || !p.changed.is_empty()
            || p.cluster_level.is_some()
            || p.activation.is_some()
            || !self.migrations.items().is_empty()
            || !self.being_deleted.is_empty()
            || self.metadata_rewrites > 0
            || self.prune.items().iter().any(PruneEntry::deleted)
            || self.stops()
    }

    /// Return the prune entries whose delete deletes data, or may
    /// ([`PruneEntry::deletes_data`]), in the order of [`Plan::prune`].
    /// Every view of a plan lists these first.
    pub fn deletes_data(&self) -> Vec<&PruneEntry> {
        self.prune
            .items()
            .iter()
            .filter(|p| p.deletes_data())
            .collect()
    }

    /// Return the adopted objects that lose a value
    /// ([`Adoption::lost_values`]). Every view of a plan lists these with
    /// [`Plan::deletes_data`].
    pub fn loses_values(&self) -> Vec<&Adoption> {
        self.adopts
            .items()
            .iter()
            .filter(|a| !a.lost_values().is_empty())
            .collect()
    }

    /// Set `summary.deleted_with_data` from the prune entries.
    pub fn count_deleted_with_data(&mut self) {
        self.packages.summary.deleted_with_data = self
            .deletes_data()
            .iter()
            .filter(|p| p.data.as_ref().is_some_and(|d| d.answer == DataAnswer::Yes))
            .count();
    }

    /// Return true when a deploy would stop on a conflict, a refused write, or
    /// a refused prune delete. Migrations are excluded because
    /// `--accept-migrations` allows them.
    pub fn stops(&self) -> bool {
        !self.conflicts.items().is_empty()
            || !self.admission.items().is_empty()
            || self
                .prune
                .items()
                .iter()
                .any(|p| p.fate == PruneFate::DeleteRefused)
    }

    pub fn to_json(&self) -> String {
        serde_json::to_string_pretty(self).expect("a Plan serializes")
    }

    pub fn to_yaml(&self) -> Result<String, crate::yaml::SerializeError> {
        crate::yaml::to_string(self)
    }
}

impl From<&MigrationPair> for Migration {
    fn from(p: &MigrationPair) -> Self {
        Migration {
            slot: p.slot.clone(),
            source: p.source.display_id(),
            target: p.target.display_id(),
            reason: p.reason.clone(),
            replaced: p.replaced.clone(),
            older_data: p.older_data.clone(),
        }
    }
}

impl Packages {
    pub fn of(diff: &PackageDiff, detail: Detail) -> Self {
        let labels = diff.labelled.then_some(&diff.labels);
        let manifests = match detail {
            Detail::Manifests(index) => Some(index),
            Detail::Plain | Detail::Fields => None,
        };
        let fields = !matches!(detail, Detail::Plain);
        let shown = fields.then(|| FieldChange::all_of(diff));
        let changed = |c| ChangedPackage::of(c, shown.as_ref(), labels, manifests);
        Packages {
            added: diff
                .added
                .iter()
                .map(|p| PackageEntry::of(p, manifests, Side::New))
                .collect(),
            removed: diff
                .removed
                .iter()
                .map(|p| PackageEntry::of(p, manifests, Side::Old))
                .collect(),
            changed: diff.changed.iter().map(changed).collect(),
            cluster_level: diff.cluster_level.as_ref().map(changed),
            activation: diff.activation.as_ref().map(|a| ActivationChange {
                old: a.old.clone(),
                new: a.new.clone(),
            }),
            unchanged: diff.unchanged,
            summary: Summary {
                added: diff.added.len(),
                removed: diff.removed.len(),
                changed: diff.changed.len(),
                unchanged: diff.unchanged,
                replaced: diff.replaces.len(),
                deleted_with_data: 0,
            },
        }
    }
}

impl Packages {
    /// Take every package's `manifests` out, leaving the packages as at
    /// `--detail fields`, and give them by object id with the key of the
    /// package that lists them (`_cluster` for `cluster_level`). An object
    /// two packages list moved between them and has the same sides in each;
    /// it carries the package it moves to, not the one that removes it.
    pub fn take_manifests(&mut self) -> BTreeMap<String, (String, ManifestSides)> {
        let mut out: BTreeMap<String, (String, ManifestSides)> = BTreeMap::new();
        let mut put = |key: &str,
                       manifests: Option<BTreeMap<String, ManifestSides>>,
                       removes: &dyn Fn(&str) -> bool| {
            for (id, sides) in manifests.into_iter().flatten() {
                if removes(&id) && out.contains_key(&id) {
                    continue;
                }
                out.insert(id, (key.to_string(), sides));
            }
        };
        for p in &mut self.removed {
            put(&p.key, p.manifests.take(), &|_| true);
        }
        for p in &mut self.added {
            put(&p.key, p.manifests.take(), &|_| false);
        }
        for c in self.changed.iter_mut().chain(self.cluster_level.as_mut()) {
            let removed = c.removed_resources.clone();
            put(&c.key, c.manifests.take(), &|id| {
                removed.iter().any(|r| r == id)
            });
        }
        out
    }

    /// Drop each modified resource's field changes, leaving the packages
    /// as at `--detail plain`.
    pub fn drop_field_changes(&mut self) {
        for c in self.changed.iter_mut().chain(self.cluster_level.as_mut()) {
            for m in &mut c.modified_resources {
                m.changes = None;
            }
        }
    }
}

impl PackageEntry {
    /// Construct a [`PackageEntry`] for `p` on `side` (`Side::New` for an
    /// added package, `Side::Old` for a removed one).
    fn of(p: &PackageInfo, manifests: Option<&ManifestIndex>, side: Side) -> Self {
        PackageEntry {
            key: p.key.clone(),
            version: p.version.clone(),
            resources: p.resource_count,
            kept_resources: p.kept.iter().map(|id| id.display_id()).collect(),
            manifests: manifests.map(|index| {
                let ids: Vec<ResourceId> = index
                    .package_resources(&p.key, side)
                    .into_iter()
                    .filter(|id| !p.kept.contains(id))
                    .collect();
                index.render(&ids)
            }),
        }
    }
}

impl ChangedPackage {
    fn of(
        c: &PackageChangeDiff,
        shown: Option<&ShownFieldChanges>,
        labels: Option<&HashMap<ResourceId, Vec<Vec<ChangeLabel>>>>,
        manifests: Option<&ManifestIndex>,
    ) -> Self {
        let (removed, kept) = c.removed_and_kept();
        ChangedPackage {
            key: c.key.clone(),
            old_version: c.old_version.clone(),
            new_version: c.new_version.clone(),
            added_resources: c.added_resources.iter().map(|id| id.display_id()).collect(),
            removed_resources: removed.iter().map(|id| id.display_id()).collect(),
            kept_resources: kept.iter().map(|id| id.display_id()).collect(),
            modified_resources: c
                .resource_diffs
                .iter()
                .map(|(id, diffs)| {
                    let resource_labels = labels.map(|l| l.get(id));
                    ModifiedResource {
                        resource: id.display_id(),
                        diff_count: diffs.len(),
                        changes: shown.map(|shown| {
                            (0..diffs.len())
                                .flat_map(|i| {
                                    let labels = resource_labels.map(|l| {
                                        l.and_then(|l| l.get(i)).cloned().unwrap_or_default()
                                    });
                                    let key = (c.key.clone(), id.display_id(), i);
                                    let parts = shown.get(&key).cloned().expect(
                                        "FieldChange::all_of shows every difference of the diff",
                                    );
                                    parts.into_iter().map(move |mut c| {
                                        c.labels = labels.clone();
                                        c
                                    })
                                })
                                .collect()
                        }),
                    }
                })
                .collect(),
            dep_affected_resources: c
                .dep_affected_resources
                .iter()
                .map(|id| id.display_id())
                .collect(),
            manifests: manifests.map(|index| {
                index.render(
                    c.resource_diffs
                        .iter()
                        .map(|(id, _)| id)
                        .chain(&c.added_resources)
                        .chain(removed.iter().copied()),
                )
            }),
        }
    }
}

/// The field changes of each difference of a plan, by package key,
/// resource, and the difference's index among the resource's differences.
type ShownFieldChanges = BTreeMap<(String, String, usize), Vec<FieldChange>>;

impl FieldChange {
    /// Return the field changes of every difference in `diff`. The
    /// differences share one [`SplitBudget`], spent in the order of the
    /// map's keys, so the same diff always splits the same differences.
    fn all_of(diff: &PackageDiff) -> ShownFieldChanges {
        let differences: BTreeMap<(String, String, usize), (bool, &Difference)> = diff
            .changed_with_cluster_level()
            .flat_map(|c| {
                c.resource_diffs.iter().flat_map(move |(id, diffs)| {
                    let secret = id.group_kind() == crate::manifest::kinds::SECRET;
                    diffs
                        .iter()
                        .enumerate()
                        .map(move |(i, d)| ((c.key.clone(), id.display_id(), i), (secret, d)))
                })
            })
            .collect();
        let mut budget = SplitBudget::new();
        differences
            .into_iter()
            .map(|(key, (secret, d))| (key, Self::of(secret, d, &mut budget)))
            .collect()
    }

    /// Return the field changes a JSON plan lists for `d`, with secret
    /// values redacted and large values split or capped
    /// ([`super::redact::shown_changes`]). `is_secret` indicates whether
    /// the resource is a Secret (`types::is_secret`). Values outside Secret
    /// fields and `checksum/*` annotations are shown as stored in the build
    /// and cluster.
    pub(crate) fn of(is_secret: bool, d: &Difference, budget: &mut SplitBudget) -> Vec<Self> {
        super::redact::shown_changes(is_secret, d, budget)
            .into_iter()
            .map(|c| {
                let change = match c.kind {
                    DiffKind::MissingInB => ChangeKind::Removed,
                    DiffKind::ExtraInB => ChangeKind::Added,
                    DiffKind::ValueMismatch | DiffKind::TypeMismatch => ChangeKind::Changed,
                };
                let (old, old_sha256) = c.old.map(|s| (s.value, s.sha256)).unzip();
                let (new, new_sha256) = c.new.map(|s| (s.value, s.sha256)).unzip();
                FieldChange {
                    path: c.path,
                    change,
                    old,
                    new,
                    old_sha256: old_sha256.flatten(),
                    new_sha256: new_sha256.flatten(),
                    labels: None,
                }
            })
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_prune_flags_map_to_one_policy() {
        assert_eq!(
            PlanFlags::prune_policy_of(false, false),
            PrunePolicy::WarnOnly
        );
        assert_eq!(PlanFlags::prune_policy_of(true, false), PrunePolicy::Delete);
        assert_eq!(PlanFlags::prune_policy_of(false, true), PrunePolicy::Skip);
        for policy in [
            PrunePolicy::Skip,
            PrunePolicy::WarnOnly,
            PrunePolicy::Delete,
        ] {
            let flag = PlanFlags::prune_flag(policy);
            let back = PlanFlags::prune_policy_of(
                flag == Some("--prune"),
                flag == Some("--skip-orphan-check"),
            );
            assert_eq!(back, policy, "{flag:?}");
        }
    }

    #[test]
    fn the_prune_policy_is_one_field_in_json() {
        for (policy, name) in [
            (PrunePolicy::Skip, "skip"),
            (PrunePolicy::WarnOnly, "warn_only"),
            (PrunePolicy::Delete, "delete"),
        ] {
            let flags = PlanFlags {
                prune: policy,
                reconcile: false,
                force_conflicts: false,
                accept_migrations: false,
                operator_removed: false,
                prune_first: false,
                only: Vec::new(),
            };
            let json = serde_json::to_value(&flags).unwrap();
            assert_eq!(
                json,
                serde_json::json!({
                    "prune": name,
                    "reconcile": false,
                    "force_conflicts": false,
                    "accept_migrations": false,
                })
            );
            assert_eq!(serde_json::from_value::<PlanFlags>(json).unwrap(), flags);
        }
    }

    /// `--only` is one more flag in a saved plan, left out when not given,
    /// so a plan written before it existed reads as a deploy of the whole
    /// build.
    #[test]
    fn only_is_left_out_of_the_flags_unless_given() {
        let flags = PlanFlags {
            prune: PrunePolicy::WarnOnly,
            reconcile: false,
            force_conflicts: false,
            accept_migrations: false,
            operator_removed: false,
            prune_first: false,
            only: PlanFlags::only_of(&["web/b".into(), "app/a".into(), "web/b".into()]),
        };
        assert_eq!(flags.only, ["app/a", "web/b"]);
        let json = serde_json::to_value(&flags).unwrap();
        assert_eq!(json["only"], serde_json::json!(["app/a", "web/b"]));
        assert_eq!(serde_json::from_value::<PlanFlags>(json).unwrap(), flags);
        let whole = PlanFlags {
            only: Vec::new(),
            ..flags
        };
        let json = serde_json::to_value(&whole).unwrap();
        assert!(json.get("only").is_none(), "{json}");
        assert_eq!(serde_json::from_value::<PlanFlags>(json).unwrap(), whole);
    }

    #[test]
    fn a_store_path_is_the_store_entry_of_a_path_inside_it() {
        assert_eq!(
            store_path_of("/nix/store/abc-kix-0.1.0/bin/kix").as_deref(),
            Some("/nix/store/abc-kix-0.1.0")
        );
        assert_eq!(store_path_of("/home/u/target/debug/kix"), None);
        assert_eq!(store_path_of("/nix/store/"), None);
    }

    /// The build and the deployed record are named by their Activation
    /// record's identity hash and store path.
    #[test]
    fn a_plan_names_its_build_and_the_deployed_record() {
        let record = serde_json::json!({
            "apiVersion": keys::API_VERSION,
            "kind": "Activation",
            "metadata": {"name": "c-1a2b", "annotations": {
                keys::IDENTITY_HASH: "id-old",
                keys::BUILT_VIA: "/nix/store/old-cluster-c",
            }},
        });
        let deployed = DeployedBuild::of_manifests(&[record]).expect("a record");
        assert_eq!(deployed.activation, "c-1a2b");
        assert_eq!(deployed.identity_hash.as_deref(), Some("id-old"));
        assert_eq!(
            deployed.store_path.as_deref(),
            Some("/nix/store/old-cluster-c")
        );
        assert_eq!(DeployedBuild::of_manifests(&[]), None);
    }

    /// A prune delete is a change even when no package changes.
    #[test]
    fn a_prune_delete_alone_is_a_change() {
        let empty = super::super::diff_graphs(
            &crate::eval::store_graph::StoreGraph::empty("c"),
            &crate::eval::store_graph::StoreGraph::empty("c"),
        );
        let mut plan = Plan::new(
            KixBuild::current(&crate::version::running().to_string()),
            MadeBy::DryRun,
            "c",
            Build::of(&crate::eval::store_graph::StoreGraph::empty("c")),
            &empty,
            Detail::Plain,
            &[],
            NotCheckedReason::BuildsOnly,
        );
        assert!(!plan.has_changes());
        let entry = |fate| PruneEntry::new("ConfigMap/x@app".into(), fate, None);
        plan.prune = Checked::found(vec![entry(PruneFate::KeptWarnOnly)]);
        assert!(!plan.has_changes());
        plan.prune = Checked::found(vec![entry(PruneFate::Delete)]);
        assert!(plan.has_changes());
        assert!(!plan.stops());
    }

    /// A plan names the Kubernetes cluster it read, and a plan file written
    /// before the field existed reads as one that names none.
    #[test]
    fn a_plan_names_its_kubernetes_cluster() {
        let empty = super::super::diff_graphs(
            &crate::eval::store_graph::StoreGraph::empty("c"),
            &crate::eval::store_graph::StoreGraph::empty("c"),
        );
        let mut plan = Plan::new(
            KixBuild::current(&crate::version::running().to_string()),
            MadeBy::DryRun,
            "c",
            Build::of(&crate::eval::store_graph::StoreGraph::empty("c")),
            &empty,
            Detail::Plain,
            &[],
            NotCheckedReason::BuildsOnly,
        );
        plan.kubernetes = Some(crate::cluster::binding::Target {
            context: Some("prod".into()),
            server: Some("https://prod.example:6443".into()),
        });
        let mut value = serde_json::to_value(&plan).unwrap();
        assert_eq!(
            value["kubernetes"],
            serde_json::json!({"context": "prod", "server": "https://prod.example:6443"})
        );
        assert_eq!(serde_json::from_value::<Plan>(value.clone()).unwrap(), plan);

        value.as_object_mut().unwrap().remove("kubernetes");
        assert_eq!(
            serde_json::from_value::<Plan>(value).unwrap().kubernetes,
            None
        );
    }

    #[test]
    fn checked_and_not_checked_read_differently() {
        let none: Checked<Conflict> = Checked::found(Vec::new());
        let unknown: Checked<Conflict> = Checked::not_checked(NotCheckedReason::ReadOnly);
        assert_eq!(
            serde_json::to_value(&none).unwrap(),
            serde_json::json!({"status": "checked", "items": []})
        );
        assert_eq!(
            serde_json::to_value(&unknown).unwrap(),
            serde_json::json!({"status": "not_checked", "reason": "read_only"})
        );
    }
}
