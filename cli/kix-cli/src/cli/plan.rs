//! Arguments of `kix diff` and `kix plan`, and the planning flags `kix deploy`
//! shares.

use clap::ValueEnum;

#[derive(clap::Args)]
pub struct DiffArgs {
    /// Cluster name
    pub cluster: String,

    /// The build to compare against: a previous build (its
    /// `kix.run/built-via` store path, or a result directory containing
    /// `kix-packages.json`) or a manifest directory from `kix snapshot` or
    /// `kix export`
    #[arg(long, value_name = "PATH")]
    pub from: Option<String>,

    /// Read the target build from a `.kixbundle` file instead of evaluating.
    /// Without `--from` or `--from-bundle`, compares against an empty
    /// baseline.
    #[arg(long, value_name = "FILE")]
    pub bundle: Option<std::path::PathBuf>,

    /// Compare against the build in this `.kixbundle` file
    #[arg(
        long,
        value_name = "FILE",
        requires = "bundle",
        conflicts_with = "from"
    )]
    pub from_bundle: Option<std::path::PathBuf>,

    /// Detail level for `--output json` and `--output yaml` (text and Markdown
    /// output are unaffected)
    #[arg(long, value_enum, default_value_t = Detail::Plain)]
    pub detail: Detail,

    /// Write the comparison to a `.kixplan` file (same format as
    /// `kix plan --out`), regardless of `--detail` and `--output`
    #[arg(long, value_name = "FILE")]
    pub out: Option<std::path::PathBuf>,
}

/// Detail level for changed resources in JSON and YAML output of `kix diff`
/// and `kix plan --read-only`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, ValueEnum)]
pub enum Detail {
    /// Resource names and changed field counts only.
    Plain,
    /// Include each changed field with its old and new values.
    Fields,
    /// Include the full old and new manifests for each changed, added, or
    /// removed resource.
    Manifests,
}

#[derive(clap::Args)]
pub struct PlanCommandArgs {
    #[command(flatten)]
    pub plan: PlanArgs,

    /// Compare the build with the live cluster using only `get` and `list`
    /// permissions, with no server-side dry run.
    ///
    /// When the deployed build is available locally, field changes are
    /// classified as either committed changes or live drift. A read-only plan
    /// cannot see what only a write shows: admission webhook mutations or
    /// rejections, field ownership conflicts, and deploy-time refusals. It
    /// lists these as not checked.
    #[arg(
        long,
        conflicts_with_all = [
            "offline",
            "reconcile",
            "prune",
            "prune_first",
            "skip_orphan_check",
            "force_conflicts",
            "accept_migrations",
            "deployed_bundles",
            "only",
        ]
    )]
    pub read_only: bool,

    /// Detail level for `--output json` and `--output yaml` of a read-only
    /// plan (text and Markdown output are unaffected)
    #[arg(long, value_enum, default_value_t = Detail::Plain, requires = "read_only")]
    pub detail: Detail,

    /// Write the plan to a `.kixplan` file for `kix deploy --plan` or Kix
    /// Enterprise. Includes changed fields, the build's dependency graph, and
    /// full old and new manifests with Secret values redacted.
    #[arg(long, value_name = "FILE")]
    pub out: Option<std::path::PathBuf>,
}

/// Shared planning arguments for `kix plan` and `kix deploy`.
#[derive(clap::Args, Clone, Debug)]
pub struct PlanArgs {
    /// Cluster name
    pub cluster: String,

    /// Plan against the cached build this machine last deployed, not the
    /// cluster.
    ///
    /// The plan sees no live state, in-flight or failed deploys, or orphans
    /// kept by earlier deploys. It gets no server-side dry run. `kix plan`
    /// and `kix deploy --dry-run` never contact the cluster. `kix deploy`
    /// shows this plan, connects once you confirm, and re-plans live. It
    /// stops without applying if plans differ.
    #[arg(long)]
    pub offline: bool,

    /// Re-apply all resources even if activation identity matches (heal drift)
    #[arg(long)]
    pub reconcile: bool,

    /// Delete orphaned resources left from the previous activation or earlier
    /// deploys (`kix plan` dry-runs each deletion). Without this flag, orphans
    /// are kept and recorded on the new Activation for a later `--prune` or
    /// `kix gc`.
    #[arg(long)]
    pub prune: bool,

    /// Do not look for orphaned resources at all, and leave them to `kix gc`
    #[arg(long, conflicts_with = "prune")]
    pub skip_orphan_check: bool,

    /// Delete orphaned resources before applying any changes (implies
    /// `--prune`). Use this when a full cluster cannot start new workloads
    /// until removed ones free CPU, memory, or ports. Removed resources stop
    /// before new ones start, so a renamed Deployment or Service is
    /// unavailable until the new resource is ready.
    #[arg(long, conflicts_with = "skip_orphan_check")]
    pub prune_first: bool,

    /// Take ownership of fields currently owned by other field managers (SSA conflict override).
    /// Without this, conflicts surface as a 409 with the conflicting field paths and current owner.
    /// Useful when migrating resources from kubectl/helm to Kix for the first time.
    #[arg(long)]
    pub force_conflicts: bool,

    /// Acknowledge detected stateful migration pairs. Without this flag, a
    /// deploy that would remove an object that holds data from a stateful
    /// package and add another in its place is rejected (even with --yes)
    /// to prevent silent data loss, and `kix plan` exits 3. Kix does not
    /// copy data between them.
    ///
    /// Also accepts taking data back to an older version than the one that
    /// has used it, which the older version may fail to open or damage.
    #[arg(long)]
    pub accept_migrations: bool,

    /// State that the Kix operator was uninstalled, so no operator runs for
    /// this Kix cluster. Kix cannot tell an uninstalled operator from one
    /// older than this Kix, and refuses to change a Kix cluster whose records
    /// were handed to such an operator. With this flag, `kix deploy` first
    /// takes the cluster back: a queued record becomes Superseded, one the
    /// operator was deploying becomes Failed, and no record names a build for
    /// the operator any more. Later commands need no flag. Do not use it
    /// while an older operator still runs. `kix plan` records the flag and
    /// changes nothing.
    #[arg(long)]
    pub operator_removed: bool,

    /// Read the target build from a `.kixbundle` file instead of evaluating,
    /// verifying every store path against its content first
    #[arg(long, value_name = "FILE", conflicts_with = "offline")]
    pub bundle: Option<std::path::PathBuf>,

    /// Bundle file for a previously deployed build (active, failed, or retained
    /// orphan source) to use when its store path is not present locally.
    /// Matched by the Activation record's identity hash; repeatable.
    #[arg(long = "deployed-bundle", value_name = "FILE", requires = "bundle")]
    pub deployed_bundles: Vec<std::path::PathBuf>,

    /// Deploy only this package instance and the objects it depends on,
    /// given as `<namespace>/<instance>` (repeatable).
    ///
    /// The cluster's current deploy record stays as it is, and orphans are
    /// left in place. A later `kix deploy` without `--only` applies the rest
    /// of the build. Needs a cluster that Kix has deployed before, and does
    /// not combine with `--prune` or `--operator`.
    #[arg(long, value_name = "NAMESPACE/INSTANCE")]
    pub only: Vec<String>,
}
