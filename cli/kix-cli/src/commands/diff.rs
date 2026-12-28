use std::collections::{BTreeSet, HashMap, HashSet};
use std::fmt::Write;
use std::path::Path;
use std::sync::Arc;

use miette::{IntoDiagnostic, Result, miette};
use serde_json::Value;

use kix::build_source;
use kix::cluster::activation::{self, Records};
use kix::cluster::apply::{ApplyError, fixed_replaces_between_builds};
use kix::cluster::binding::Connection;
use kix::cluster::drift::{self, DriftReport, DriftVerdict};
use kix::cluster::field_manager::FieldManager;
use kix::cluster::migrate::{
    DataHeld, Instances, MigrationPair, builds_going_back, detect_migration_pairs,
    replaces_losing_data, with_older_data,
};
use kix::cluster::owned_view::{self, Observed};
use kix::cluster::revision::AppliedHashes;
use kix::cluster::scheduler::PrunePolicy;
use kix::cluster::session::Session;
use kix::cluster::snapshot::Snapshot;
use kix::cluster::tenancy::Tenancy;
use kix::cluster::{discovery, inventory};
use kix::eval::build_files::BuildFiles;
use kix::eval::package_index::{IndexedName, RecordPackageIndex};
use kix::eval::store;
use kix::eval::store_graph::StoreGraph;
use kix::manifest::keys;
use kix::manifest::lifecycle::{self, Lifecycle};
use kix::manifest::serialize::load_manifests_from_dir;
use kix::manifest::types::ResourceId;

use crate::cli::{Detail as DetailArg, DiffArgs, OutputFormat};
use crate::output::{self, CommandResponse};
use crate::plan::{self, render};
use kix::plan::document::{
    Build, Checked, DataJudgement, DeployedBuild, Detail, MadeBy, NotCheckedReason, Plan, Replaced,
};
use kix::plan::origin::{self, Sides};
use kix::plan::{Before, ManifestIndex, PackageDiff};
use kube::api::DynamicObject;

use super::CommandContext;
use crate::exit::Exit;

/// The result of `kix diff` and `kix plan --read-only`. JSON and YAML print
/// the plan document.
#[derive(serde::Serialize, schemars::JsonSchema)]
#[serde(transparent)]
pub(crate) struct DiffResult {
    /// The command, as the Markdown heading names it.
    #[serde(skip)]
    #[schemars(skip)]
    command: &'static str,
    #[serde(skip)]
    #[schemars(skip)]
    packages: PackageDiff,
    /// Stateful migration pairs detected between the old and new manifests.
    #[serde(skip)]
    #[schemars(skip)]
    migration_pairs: Vec<MigrationPair>,
    /// Against the live cluster, the objects that are not in the build. The
    /// document lists them under `prune`.
    #[serde(skip)]
    #[schemars(skip)]
    orphans: Vec<ResourceId>,
    /// The orphans that are import markers.
    #[serde(skip)]
    #[schemars(skip)]
    markers: HashSet<ResourceId>,
    /// The orphans their package keeps when removed.
    #[serde(skip)]
    #[schemars(skip)]
    keep: kix::manifest::lifecycle::KeptWhenRemoved,
    /// Whether the text lists each import marker (`-v`).
    #[serde(skip)]
    #[schemars(skip)]
    list_markers: bool,
    doc: Plan,
}

impl CommandResponse for DiffResult {
    fn text(&self) -> String {
        text_output(self)
    }

    fn render(&self, format: OutputFormat) -> Result<String> {
        match format {
            OutputFormat::Markdown => Ok(markdown_output(self)),
            other => output::render(self, other),
        }
    }
}

impl DiffResult {
    fn has_diff(&self) -> bool {
        self.doc.has_changes()
    }
}

/// Source of the old side of a diff, which determines which sections the plan
/// document can populate.
enum OldSide {
    /// A build result, where every difference comes from the new build.
    Build,
    /// A directory of manifests (a snapshot or an export), read as objects
    /// saved from the cluster. Its objects are joined to the build's by
    /// kind, namespace, and name, as live objects are.
    Manifests,
    /// The live cluster's Kix-owned view, read now or saved by
    /// `kix snapshot` with its state file.
    Live(Box<LiveSide>),
}

/// The build to compare, and what to compare it with.
pub(super) struct Comparison<'a> {
    /// The command, as the Markdown heading names it.
    pub(super) command: &'static str,
    pub(super) cluster: &'a str,
    /// Read the new build from this bundle instead of evaluating the project.
    pub(super) bundle: Option<&'a Path>,
    pub(super) baseline: Baseline<'a>,
    pub(super) detail: DetailArg,
    /// Write the comparison to this plan file.
    pub(super) out: Option<&'a Path>,
}

/// What a build is compared with.
pub(super) enum Baseline<'a> {
    /// A build or a manifest directory (`--from`).
    From(&'a str),
    /// The build in a bundle (`--from-bundle`).
    FromBundle(&'a Path),
    /// Nothing, so every object is added (`--bundle` alone).
    Empty,
    /// The live cluster's Kix-owned view.
    Live,
}

/// Run `kix diff`, which compares the build with another build and never
/// contacts the cluster.
pub fn run(args: &DiffArgs, ctx: &mut CommandContext) -> Result<Exit> {
    let baseline = match (&args.from_bundle, &args.from, &args.bundle) {
        (Some(path), _, _) => Baseline::FromBundle(path),
        (None, Some(from), _) => Baseline::From(from),
        (None, None, Some(_)) => Baseline::Empty,
        (None, None, None) => {
            return Err(miette!(
                help = format!(
                    "`kix diff` compares builds without contacting the cluster: pass `--from <PATH>` (previous build or snapshot), `--from-bundle <FILE>` (bundle), or `--bundle <FILE>` (inspect a bundle, comparing against nothing if no baseline flag is given); to compare with the live cluster, run `kix plan {} --read-only`.",
                    args.cluster
                ),
                "`kix diff` requires `--from`, `--from-bundle`, or `--bundle`."
            ));
        }
    };
    compare(
        &Comparison {
            command: "kix diff",
            cluster: &args.cluster,
            bundle: args.bundle.as_deref(),
            baseline,
            detail: args.detail,
            out: args.out.as_deref(),
        },
        ctx,
    )
}

/// Compare two store graphs and render the diff using the deploy plan format.
///
/// The new side is built from the project or loaded from a bundle. The old
/// side is loaded from a build or a bundle, or synthesized from a manifest
/// directory or the live cluster's Kix-owned view.
pub(super) fn compare(args: &Comparison, ctx: &mut CommandContext) -> Result<Exit> {
    let new_build = match args.bundle {
        Some(path) => super::read_bundle(path, &[], args.cluster)?,
        None => {
            // A status line, which `build_flake` clears before it prints the
            // library's warnings. A spinner would draw over them.
            let status = |msg: &str| output::status_line(msg);
            status(&format!("Building cluster '{}'...", args.cluster));
            super::build_flake(
                &ctx.global,
                args.cluster,
                &status,
                super::ACTIVATION_BUILD_FAILED,
            )?
        }
    };
    let warnings = new_build.warnings().to_vec();
    let new_graph = new_build.into_graph();

    let (old_graph, side) = match args.baseline {
        Baseline::FromBundle(path) => {
            let old =
                kix_bundle::read_build(path, &[], args.cluster).map_err(|e| miette!("{e}"))?;
            (old.into_graph(), OldSide::Build)
        }
        Baseline::Empty => (StoreGraph::empty(args.cluster), OldSide::Build),
        Baseline::From(from) => {
            let path = store::follow_into_store(Path::new(from));
            let on_disk = store::disk_path(&path).unwrap_or_else(|_| path.clone());
            let build = BuildFiles::is_build(&path);
            if !build && !on_disk.is_dir() {
                return Err(miette!("from directory does not exist: {from}"));
            }
            let spinner = output::spinner("Loading old side...");
            let saved = if build {
                None
            } else {
                Snapshot::read(&on_disk).map_err(|e| miette!("{e}"))?
            };
            let loaded = if build {
                let status = |msg: &str| set_spinner(&spinner, msg);
                let old = build_source::Build::local(&path, &status).into_diagnostic()?;
                (old.into_graph(), OldSide::Build)
            } else if let Some(saved) = saved {
                snapshot_side(&saved, &new_graph)
            } else {
                let manifests: Vec<Value> = load_manifests_from_dir(&on_disk)
                    .map_err(|e| miette!("failed to load manifest directory {from}: {e}"))?
                    .into_iter()
                    .map(|(_, v)| v)
                    .collect();
                (
                    StoreGraph::synthesize(&manifests, &new_graph),
                    OldSide::Manifests,
                )
            };
            clear_spinner(&spinner);
            loaded
        }
        Baseline::Live => {
            let session = ctx
                .runtime()?
                .block_on(
                    ctx.session()
                        .get_announced(|connection| crate::esay!("{}", connection.connecting())),
                )
                .map_err(|e| miette!("failed to connect to cluster: {e}"))?;
            let spinner = output::spinner("Fetching live cluster state...");
            let read = ctx.runtime()?.block_on(read_live(&session, &new_graph))?;
            let mut live = live_side(read, &new_graph);
            clear_spinner(&spinner);
            let current = live.current.as_ref().map(activation::Record::of);
            super::deploy::stops::warn(
                args.cluster,
                &kix::cluster::stops::LastWrite::of(None, current.as_ref()),
            );
            let old = place(&mut live, &new_graph);
            let spinner = output::spinner(
                "Checking for custom resources `--prune` would leave on the cluster...",
            );
            live.left_behind = ctx.runtime()?.block_on(left_behind_of(
                session.client(),
                &live.leaving,
                &live.orphans,
            ));
            clear_spinner(&spinner);
            (old, OldSide::Live(Box::new(live)))
        }
    };

    // Plan files always store full manifests, so `--out` builds the document at
    // `Detail::Manifests` before trimming it to the requested `--detail` level.
    let mut index = ManifestIndex::new(&old_graph, &new_graph);
    if let OldSide::Live(live) = &side {
        index.not_recorded(&live.unrecorded);
    }
    let detail = match (args.detail, &args.out) {
        (_, Some(_)) | (DetailArg::Manifests, None) => Detail::Manifests(&index),
        (DetailArg::Fields, None) => Detail::Fields,
        (DetailArg::Plain, None) => Detail::Plain,
    };
    let mut result = diff_graphs(&old_graph, &new_graph, &side, detail);
    result.command = args.command;
    result.list_markers = ctx.global.verbose > 0;
    result.doc.warnings = warnings;
    if let Some(path) = args.out {
        let sha256 = plan::save(result.doc.clone(), &new_graph, path)?;
        crate::esay!(
            "Saved the comparison to {} (sha256:{sha256})",
            path.display()
        );
        match args.detail {
            DetailArg::Manifests => {}
            DetailArg::Fields => drop(result.doc.packages.take_manifests()),
            DetailArg::Plain => {
                drop(result.doc.packages.take_manifests());
                result.doc.packages.drop_field_changes();
            }
        }
    }

    output::result(&result)?;
    if let OldSide::Live(live) = &side {
        for rid in &live.namespaceless {
            eprintln!(
                "{} {}",
                output::red("error:"),
                ApplyError::NoNamespace {
                    resource: rid.display_id()
                }
            );
        }
    }

    if result.has_diff() {
        return Ok(Exit::DiffHasDifferences);
    }
    Ok(Exit::Success)
}

/// Return the old side read from `saved`, the state file of a snapshot.
/// It holds what the comparison with the live cluster reads, so the
/// comparison is that one, without what needs a connection: API discovery
/// and the custom resources `--prune` would leave.
fn snapshot_side(saved: &Snapshot, new_graph: &StoreGraph) -> (StoreGraph, OldSide) {
    let read = LiveRead {
        objects: saved.observed(),
        tenancy: saved.tenancy(),
        namespaceless: Vec::new(),
        connection: None,
    };
    let mut live = live_side(read, new_graph);
    let old = place(&mut live, new_graph);
    (old, OldSide::Live(Box::new(live)))
}

/// Place each object of `live` in the package where the current record's
/// revisions, or its package index, put it, and the new build `new_graph`
/// otherwise. Set aside the orphans an earlier deploy left
/// ([`LiveSide::set_aside_left_earlier`]). Return the old side's graph.
fn place(live: &mut LiveSide, new_graph: &StoreGraph) -> StoreGraph {
    let deployed = live.deployed.take();
    live.set_aside_left_earlier(new_graph, deployed.as_ref());
    live.old_graph(new_graph, deployed.as_ref())
}

fn set_spinner(spinner: &Option<indicatif::ProgressBar>, msg: &str) {
    if let Some(sp) = spinner {
        sp.set_message(msg.to_string());
    }
}

fn diff_graphs(old: &StoreGraph, new: &StoreGraph, side: &OldSide, detail: Detail) -> DiffResult {
    let new_manifests: Vec<&Value> = new.resources.values().map(|n| &n.manifest).collect();
    let old_manifests: Vec<&Value> = old.resources.values().map(|n| &n.manifest).collect();
    // A live object carries no instance notes unless an older Kix wrote it,
    // so its instance and lifecycle come from the current record's
    // revisions.
    let none = Instances::default();
    let instances = match side {
        OldSide::Live(live) => &live.instances,
        OldSide::Build | OldSide::Manifests => &none,
    };
    let mut migration_pairs = detect_migration_pairs(&new_manifests, &old_manifests, instances);
    // The revisions on the cluster, or the old build, say which fixed fields
    // Kix applied, so the comparison shows the objects a deploy would replace,
    // and those that lose their data as migrations. Manifests in a directory
    // do not say it.
    let replaces = match side {
        OldSide::Live(live) => live.replaces.clone(),
        OldSide::Build => fixed_replaces_between_builds(&new_manifests, &old_manifests),
        OldSide::Manifests => Vec::new(),
    };
    migration_pairs.extend(with_older_data(
        replaces_losing_data(&replaces),
        builds_going_back(&new_manifests, &old_manifests),
    ));
    // Against the cluster, or objects read from it and saved to a directory,
    // compare what a deploy sends, as `kix plan` does. A live object carries
    // no graph notes, so a comparison that kept them would find every object
    // changed. Between two builds, a change of dependencies alone still shows.
    let mut packages = match side {
        OldSide::Live(live) => kix::plan::diff_sent(old, new, &live.unrecorded),
        OldSide::Manifests => kix::plan::diff_sent(old, new, &[]),
        OldSide::Build => kix::plan::diff_graphs(old, new),
    };
    packages.replaces = Replaced::of_changes(&replaces);
    packages.set_data_version_changes(
        new_manifests.iter().copied(),
        Before::in_manifests(old_manifests.iter().copied()),
    );
    // An object whose package keeps it when removed stays on the cluster, so
    // it is kept rather than removed. The old build's manifests say so, and
    // against the cluster the current record's revisions do.
    match side {
        OldSide::Live(live) => packages.keep_declared(&live.keep),
        OldSide::Build | OldSide::Manifests => packages.keep_declared(
            &kix::manifest::lifecycle::KeptWhenRemoved::of_manifests(old_manifests.iter().copied()),
        ),
    }
    let cluster = &new.cluster_name;

    let doc = match side {
        OldSide::Build => {
            origin::label_builds(&mut packages);
            let mut doc = Plan::new(
                plan::kix_build(),
                MadeBy::Builds,
                cluster,
                Build::of(new),
                &packages,
                detail,
                &migration_pairs,
                NotCheckedReason::BuildsOnly,
            );
            doc.deployed = DeployedBuild::of_manifests(old_manifests.iter().copied());
            doc
        }
        OldSide::Manifests => {
            let mut doc = Plan::new(
                plan::kix_build(),
                MadeBy::LiveRead,
                cluster,
                Build::of(new),
                &packages,
                detail,
                &migration_pairs,
                NotCheckedReason::ReadOnly,
            );
            doc.drift = Checked::not_checked(NotCheckedReason::DeployedBuildUnavailable);
            doc.deployed = DeployedBuild::of_manifests(old_manifests.iter().copied());
            doc
        }
        OldSide::Live(live) => {
            let deployed = deployed_build(new, live.current.as_ref());
            let deployed_by_rid = deployed.as_ref().map(|d| d.by_rid(new));
            let new_by_rid = manifests_by_rid(new);
            if let Some(deployed_by_rid) = &deployed_by_rid {
                let drifted: BTreeSet<ResourceId> =
                    live.drifted.iter().map(|(r, _)| r.rid.clone()).collect();
                let sides = Sides {
                    deployed: deployed_by_rid,
                    live: manifests_by_rid(old),
                    new: new_by_rid.clone(),
                    drifted: &drifted,
                    manager: &live.manager,
                };
                origin::label_live(&mut packages, &sides);
            }
            // Without the deployed build at hand, the new build's manifest of
            // an object stands in for it when the current record deployed
            // that same manifest.
            let as_new: HashMap<ResourceId, &Value> = new_by_rid
                .iter()
                .filter(|(rid, _)| live.deployed_as_new.contains(*rid))
                .map(|(rid, m)| (rid.clone(), *m))
                .collect();
            let drift = origin::live_drift(
                &live.drifted,
                &new_by_rid,
                deployed_by_rid.as_ref().or(Some(&as_new)),
                &live.manager,
            );
            let mut doc = Plan::new(
                plan::kix_build(),
                MadeBy::LiveRead,
                cluster,
                Build::of(new),
                &packages,
                detail,
                &migration_pairs,
                NotCheckedReason::ReadOnly,
            );
            doc.kubernetes = live.connection.as_ref().map(Into::into);
            doc.deployed = live
                .current
                .as_ref()
                .and_then(|r| serde_json::to_value(r).ok())
                .and_then(|r| DeployedBuild::of_record(&r));
            doc.drift = Checked::found(drift);
            doc.drift_unchecked = live.drift_unchecked;
            // A deploy with no flags keeps every orphan, so none counts as a
            // change.
            doc.prune = Checked::found(
                live.orphans
                    .iter()
                    .map(|rid| {
                        let mut entry =
                            super::plan::prune_entry(rid, &live.keep, PrunePolicy::WarnOnly, None);
                        entry.left_behind = live.left_behind.get(rid).cloned();
                        entry.import_marker = live.markers.contains(rid);
                        if let Some(judged) = live.data.get(rid) {
                            entry.set_data(DataJudgement::of(judged, None));
                        }
                        entry
                    })
                    .collect(),
            );
            doc
        }
    };
    let (orphans, markers, keep) = match side {
        OldSide::Live(live) => (
            live.orphans.clone(),
            live.markers.clone(),
            live.keep.clone(),
        ),
        _ => (Vec::new(), HashSet::new(), Default::default()),
    };
    DiffResult {
        command: "kix diff",
        packages,
        migration_pairs,
        orphans,
        markers,
        keep,
        list_markers: false,
        doc,
    }
}

fn manifests_by_rid(graph: &StoreGraph) -> HashMap<ResourceId, &Value> {
    graph
        .resources
        .values()
        .map(|n| (ResourceId::from_value(&n.manifest), &n.manifest))
        .collect()
}

/// The deployed build referenced by the current Activation record.
enum Deployed {
    /// The current record matches the build being compared.
    New,
    Loaded(Box<StoreGraph>),
}

impl Deployed {
    fn by_rid<'a>(&'a self, new: &'a StoreGraph) -> HashMap<ResourceId, &'a Value> {
        manifests_by_rid(match self {
            Deployed::New => new,
            Deployed::Loaded(g) => g,
        })
    }
}

/// Load the store graph for the build referenced by `current`, returning
/// [`Deployed::New`] when its identity hash matches `new_graph` or loading
/// `kix.run/built-via` when that store path still exists locally.
fn deployed_build(
    new_graph: &StoreGraph,
    current: Option<&kube::api::DynamicObject>,
) -> Option<Deployed> {
    let annotations = current.and_then(|r| r.metadata.annotations.as_ref())?;
    let new_record_hash = new_graph
        .resources
        .values()
        .find(|node| lifecycle::is_record(&node.manifest))
        .and_then(|node| keys::get(&node.manifest, keys::IDENTITY_HASH));
    if new_record_hash.is_some()
        && new_record_hash == keys::get_meta(annotations, keys::IDENTITY_HASH)
    {
        return Some(Deployed::New);
    }
    let built_via = Path::new(keys::get_meta(annotations, keys::BUILT_VIA)?);
    if !BuildFiles::is_build(built_via) {
        return None;
    }
    let graph = build_source::Build::local(built_via, &|_| {})
        .ok()?
        .into_graph();
    Some(Deployed::Loaded(Box::new(graph)))
}

/// Live cluster state collected for a cluster diff, from the cluster or
/// from a snapshot's state file.
struct LiveSide {
    /// Kix-owned view of each compared object read from the cluster. It
    /// holds no import marker a revision lists, because Kix writes no object
    /// for one ([`LiveSide::old_graph`]).
    manifests: Vec<Value>,
    /// Build resources that `kix deploy` would reject with [`ApplyError::NoNamespace`].
    namespaceless: Vec<ResourceId>,
    /// Current Activation record (newest Active or Degraded).
    current: Option<kube::api::DynamicObject>,
    /// The package index of the current record's build: from its
    /// revisions, or its stored index ([`kix::cluster::tenancy::Tenancy::index_of`]).
    deployed: Option<RecordPackageIndex>,
    /// The import markers of the current record's build
    /// ([`kix::cluster::tenancy::Tenancy::imports_of`]).
    imports: Vec<kix::cluster::revision::RevisionImport>,
    /// The import markers that changed and whose old content no revision
    /// recorded, set by [`LiveSide::old_graph`].
    unrecorded: Vec<ResourceId>,
    /// The package instance and lifecycle the current record's revisions
    /// give each object, which a migration pair reads for a live object.
    instances: Instances,
    /// The field manager the Kix cluster's fields are read under.
    manager: FieldManager,
    /// Each compared object [`drift::check_object`] finds drifted, with its
    /// report.
    drifted: Vec<(DriftReport, DynamicObject)>,
    /// The objects of the new build that the current record's revisions
    /// name with the new build's object hash: the current record deployed
    /// the new build's manifest of each.
    deployed_as_new: HashSet<ResourceId>,
    /// How many compared objects the drift check cannot judge
    /// ([`DriftVerdict::Unstamped`] or [`DriftVerdict::NoFieldset`]).
    drift_unchecked: usize,
    /// The live objects a deploy of the build would find orphaned: each
    /// stamped, prunable object that is not in the build, sorted.
    orphans: Vec<ResourceId>,
    /// The orphans that are import markers ([`kix::plan::import_markers`]).
    markers: HashSet<ResourceId>,
    /// The Kubernetes cluster the objects were read from, or `None` when
    /// they were read from a snapshot.
    connection: Option<Connection>,
    /// Each kind the build no longer declares, with the orphan that declares
    /// it ([`kix::plan::kinds_leaving`]), judged like `data` by every live
    /// object.
    leaving: Vec<(ResourceId, String)>,
    /// For each orphan that declares a kind the build no longer declares,
    /// the objects of that kind a `kix deploy --prune` would leave on the
    /// cluster.
    left_behind: HashMap<ResourceId, kix::plan::document::LeftBehind>,
    /// What Kix knows about the data of each orphan, judged by its live
    /// object before [`LiveSide::set_aside_left_earlier`] takes some of
    /// them out of `manifests`.
    data: HashMap<ResourceId, kix::cluster::migrate::Judged>,
    /// The objects the current record's revisions keep when they leave the
    /// build, which no prune deletes.
    keep: kix::manifest::lifecycle::KeptWhenRemoved,
    /// The replaces a deploy of the new build would make for a fixed field
    /// ([`kix::plan::fixed_replaces`]).
    replaces: Vec<kix::cluster::apply::ChangeAction>,
}

impl LiveSide {
    /// Record the orphans, and take out of `manifests` the ones that are not
    /// in the deployed build either. An earlier deploy left those on the
    /// cluster, so the build does not remove them, and `kix plan` lists
    /// them only as orphans. Without the deployed record's package index,
    /// every orphan except the import markers stays in `manifests`.
    fn set_aside_left_earlier(&mut self, new: &StoreGraph, deployed: Option<&RecordPackageIndex>) {
        // A build does not make its import markers, so a marker an older Kix
        // applied left the build, as a deploy finds.
        let in_build = new.made();
        let is_orphan = |m: &Value| {
            lifecycle::lifecycle_of(m).prunable() && !in_build.contains(&ResourceId::from_value(m))
        };
        self.orphans = self
            .manifests
            .iter()
            .filter(|m| is_orphan(m))
            .map(ResourceId::from_value)
            .collect();
        self.orphans.sort();
        self.markers = kix::plan::import_markers(&[&self.manifests], &self.orphans);
        self.data = kix::cluster::migrate::judge_deletes(&self.orphans, &self.manifests);
        self.leaving = kix::plan::kinds_leaving(
            &self.manifests,
            &self.orphans,
            new.resources.values().map(|r| &r.manifest),
        );
        let Some(deployed) = deployed else {
            // No build makes an import marker, so a marker on the cluster is
            // an orphan that belongs to no package. The orphan list names it.
            let markers = &self.markers;
            self.manifests
                .retain(|m| !markers.contains(&ResourceId::from_value(m)));
            return;
        };
        let named: HashSet<ResourceId> = deployed
            .hashes()
            .into_iter()
            .filter_map(|h| match deployed.name_of(h) {
                Some(IndexedName::Named(rid)) => Some(rid),
                Some(IndexedName::GroupUnknown(_)) | None => None,
            })
            .collect();
        // An index an older Kix wrote may not name its objects. Its objects
        // still carry the identity hash that older Kix stamped.
        let hashes = deployed.hashes();
        self.manifests.retain(|m| {
            !is_orphan(m)
                || named.contains(&ResourceId::from_value(m))
                || keys::get(m, keys::IDENTITY_HASH).is_some_and(|h| hashes.contains(h))
        });
    }

    /// Return the old side of the comparison with the build `new`: the
    /// compared objects, placed by the deployed build's package index
    /// `deployed`, with each import marker of the deployed build
    /// ([`owned_view::imports_as_deployed`]). The imports join only here,
    /// because Kix writes no object for one. The orphans are objects read
    /// from the cluster, so they hold a marker only when an older Kix applied
    /// an object for it. Record the markers whose old content is not known in
    /// `unrecorded`.
    fn old_graph(&mut self, new: &StoreGraph, deployed: Option<&RecordPackageIndex>) -> StoreGraph {
        let built = new.manifests_by_hash();
        let imports = owned_view::imports_as_deployed(&self.imports, &built, &mut self.manifests);
        let manifests: Vec<&Value> = self.manifests.iter().chain(&imports.manifests).collect();
        let graph = StoreGraph::synthesize_placed(&manifests, new, &Vec::from_iter(deployed));
        self.unrecorded = imports.unrecorded;
        graph
    }
}

/// Fetch the live cluster's Kix-owned view for `new_graph`'s cluster from
/// the Kubernetes cluster of `connection`.
/// Return, for each orphan that declares a kind the new build no longer
/// declares, the objects of that kind a `kix deploy --prune` would leave on
/// the cluster ([`super::plan::left_behind`]). The listing only reads.
async fn left_behind_of(
    client: &kube::Client,
    leaving: &[(ResourceId, String)],
    orphans: &[ResourceId],
) -> HashMap<ResourceId, kix::plan::document::LeftBehind> {
    if leaving.is_empty() {
        return HashMap::new();
    }
    let deleting: HashSet<ResourceId> = orphans.iter().cloned().collect();
    super::plan::left_behind(client, leaving, &deleting).await
}

async fn read_live(session: &Session, new_graph: &StoreGraph) -> Result<LiveRead> {
    let client = session.client().clone();
    let connection = session.connection().clone();

    crate::esay!("Discovering API resources...");

    let discovery = discovery::discover_resources(&client)
        .await
        .map_err(|e| miette!("{e}"))?;

    // Open `Records` to run the domain migration gate. Because live objects are
    // upgraded to the current domain before comparison, skipping the gate on an
    // unmigrated cluster would rename the live `activations.<retired>` CRD to
    // the new domain and falsely report it as in sync.
    let records = Records::open(&client, &discovery).map_err(|e| miette!("{e}"))?;

    crate::esay!(
        "Fetching managed resources ({} resource types)...",
        discovery.len()
    );

    // Scope the sweep to this Kix cluster so resources belonging to another Kix
    // cluster on the same Kubernetes cluster do not appear as removals.
    let sweep = inventory::sweep_managed(
        &client,
        &discovery,
        &records,
        inventory::SweepScope::Cluster(&new_graph.cluster_name),
    )
    .await
    .map_err(|e| miette!("failed to fetch resources: {e}"))?;

    crate::esay!(
        "Fetched {} resources across {} resource types{}",
        sweep.managed.len(),
        discovery.len() - sweep.forbidden.len(),
        crate::output::forbidden_note(&sweep.forbidden),
    );
    for note in sweep.scope_notes() {
        crate::esay!("{note}");
    }

    let mut namespaceless = kix::cluster::apply::namespaceless(&discovery, &new_graph.made());
    namespaceless.sort();
    let manager = sweep.tenancy.manager_of(&new_graph.cluster_name);
    Ok(LiveRead {
        objects: sweep
            .managed
            .into_iter()
            .map(|o| Observed::read(Arc::unwrap_or_clone(o), &manager))
            .collect(),
        tenancy: sweep.tenancy,
        namespaceless,
        connection: Some(connection),
    })
}

/// The Kix objects and state of one Kix cluster, read from the cluster or
/// from a snapshot `kix snapshot` saved.
struct LiveRead {
    /// The Kix cluster's objects, Activation records included.
    objects: Vec<Observed>,
    tenancy: Tenancy,
    /// Build resources that `kix deploy` would reject with
    /// [`ApplyError::NoNamespace`]. Empty for a snapshot, which saves no
    /// API discovery.
    namespaceless: Vec<ResourceId>,
    /// The Kubernetes cluster the objects were read from, or `None` for a
    /// snapshot.
    connection: Option<Connection>,
}

/// Compare `read` with the new build `new_graph`: the Kix-owned view of
/// each object, its drift, and what places it.
fn live_side(read: LiveRead, new_graph: &StoreGraph) -> LiveSide {
    let LiveRead {
        objects,
        tenancy,
        namespaceless,
        connection,
    } = read;
    // Exclude resources that this build drops when another Kix cluster still
    // deploys them, matching `kix deploy --prune`.
    let in_build = new_graph.made();
    let tenancy = &tenancy;
    let (elsewhere, mut compared): (Vec<_>, Vec<_>) = objects.into_iter().partition(|o| {
        !in_build.contains(&kix::cluster::drift::resource_id(&o.obj))
            && !tenancy.still_deployed_by_others(&o.obj).is_empty()
    });
    if !elsewhere.is_empty() {
        crate::esay!(
            "Not comparing {} object(s) that left the build because another Kix cluster still deploys them.",
            elsewhere.len()
        );
    }

    let records: Vec<activation::Record> = compared
        .iter()
        .filter(|o| lifecycle::lifecycle_of_live(&o.obj) == Lifecycle::Record)
        .map(|o| activation::Record::of(&o.obj))
        .collect();
    let applied = AppliedHashes::of(&records, tenancy.revisions());

    let current = activation::keep_current_record(&mut compared);
    let current_record = current.as_ref().map(activation::Record::of);
    let deployed = current_record
        .as_ref()
        .and_then(|record| tenancy.index_of(record));
    let imports = current_record
        .as_ref()
        .map(|record| tenancy.imports_of(record))
        .unwrap_or_default();
    let instances = match current_record.as_ref().and_then(|r| r.revisions.as_ref()) {
        Some(Ok(map)) => {
            Instances::of_revisions(map.instances.values().filter_map(|n| tenancy.revision(n)))
        }
        _ => Instances::default(),
    };
    let keep = match current_record.as_ref().and_then(|r| r.revisions.as_ref()) {
        Some(Ok(map)) => kix::cluster::revision::kept_when_removed(
            map.instances
                .values()
                .chain(&map.kept_orphans)
                .filter_map(|n| tenancy.revision(n))
                .flat_map(|r| &r.spec.objects),
        ),
        _ => Default::default(),
    };
    let manager = tenancy.manager_of(&new_graph.cluster_name);
    let preferred = current.as_ref().and_then(|c| c.metadata.name.clone());
    let (drifted, drift_unchecked) =
        check_drift(&compared, &applied, &manager, preferred.as_deref());
    let built = new_graph.manifests_by_hash();
    let deployed_as_new: HashSet<ResourceId> = preferred
        .as_deref()
        .map(|record| {
            new_graph
                .resources
                .values()
                .map(|r| &r.manifest)
                .filter(|m| {
                    let rid = ResourceId::from_value(m);
                    applied.names(&rid, &kix::manifest::hash::object_hash(m), record)
                })
                .map(ResourceId::from_value)
                .collect()
        })
        .unwrap_or_default();
    let replaces = {
        let live: Vec<&DynamicObject> = compared.iter().map(|o| &o.obj).collect();
        kix::plan::fixed_replaces(
            new_graph.resources.values().map(|r| &r.manifest),
            &live,
            tenancy,
        )
    };
    let manifests = owned_view::kix_owned_manifests_of(compared, &built, &applied, &manager);

    LiveSide {
        manifests,
        namespaceless,
        current,
        deployed,
        imports,
        unrecorded: Vec::new(),
        instances,
        manager,
        drifted,
        drift_unchecked,
        deployed_as_new,
        orphans: Vec::new(),
        markers: HashSet::new(),
        connection,
        leaving: Vec::new(),
        left_behind: HashMap::new(),
        data: HashMap::new(),
        keep,
        replaces,
    }
}

/// Run [`drift::check_object`] on each of `objects` against the fields
/// `manager` applied, reading each one's applied hash from `applied` as a
/// reader with no new build does ([`AppliedHashes::for_live`]), preferring
/// the record `current`. Return the drifted ones with their reports, and how
/// many the check cannot judge because their applied hash is not known or
/// they have no Kix `managedFields` entry.
fn check_drift(
    objects: &[Observed],
    applied: &AppliedHashes,
    manager: &FieldManager,
    current: Option<&str>,
) -> (Vec<(DriftReport, DynamicObject)>, usize) {
    let mut drifted = Vec::new();
    let mut unchecked = 0;
    // A deploy writes its Activation record as its own state, not as an
    // object of the build, so no revision holds an applied hash for it. The
    // planner does not check records for drift either.
    let checked = objects
        .iter()
        .filter(|o| lifecycle::lifecycle_of_live(&o.obj) != Lifecycle::Record);
    for observed in checked {
        let report =
            drift::check_observed(observed, applied.for_observed(observed, current), manager);
        match report.verdict {
            DriftVerdict::Drifted { .. } => drifted.push((report, observed.obj.clone())),
            DriftVerdict::Unstamped | DriftVerdict::NoFieldset => unchecked += 1,
            // `check_object` reports only on live objects, so never `Missing`.
            DriftVerdict::InSync => {}
        }
    }
    (drifted, unchecked)
}

fn clear_spinner(spinner: &Option<indicatif::ProgressBar>) {
    if let Some(sp) = spinner {
        sp.finish_and_clear();
    }
}

fn text_output(result: &DiffResult) -> String {
    let pkg = &result.packages;
    let mut out = String::new();

    let total_pkgs = pkg.added.len() + pkg.removed.len() + pkg.changed.len() + pkg.unchanged;
    // The count is progress, which `-q` hides.
    if total_pkgs > 0 && !output::quiet() {
        let _ = writeln!(
            out,
            "{} packages: {} unchanged, {} changed, {} added, {} removed",
            total_pkgs,
            pkg.unchanged,
            pkg.changed.len(),
            pkg.added.len(),
            pkg.removed.len(),
        );
    }

    // Always render resource-level detail.
    out.push_str(&plan::render_package_plan(pkg, true));

    if let Some(a) = &pkg.activation {
        let _ = writeln!(
            out,
            "\n  {} {} -> {}",
            output::bold("Activation:"),
            output::dim(a.old.as_deref().unwrap_or("(none)")),
            output::green(a.new.as_deref().unwrap_or("(none)")),
        );
    }

    if pkg.has_changes() {
        out.push('\n');
    }

    let replaces = plan::render_replaces(&result.packages.replaces, false);
    if !replaces.is_empty() {
        out.push_str(&replaces);
        out.push('\n');
    }

    let data_versions = plan::render_data_version_changes(&result.packages.data_version_changes);
    if !data_versions.is_empty() {
        out.push_str(&data_versions);
        out.push('\n');
    }

    if !result.migration_pairs.is_empty() {
        out.push_str(&crate::plan::migrations::diff(
            &crate::plan::migrations::of_pairs(&result.migration_pairs),
        ));
        out.push('\n');
    }

    if !result.orphans.is_empty() {
        let holding_data: HashMap<ResourceId, DataHeld> = result
            .orphans
            .iter()
            .filter_map(|rid| {
                let id = rid.display_id();
                let entry = result.doc.prune.items().iter().find(|p| p.resource == id)?;
                entry.holds_data.then(|| (rid.clone(), entry.data_held()))
            })
            .collect();
        out.push_str(&plan::render_plan_orphans(
            &result.orphans,
            &result.markers,
            &result.keep,
            &holding_data,
            &plan::kept_orphans_fate(&result.doc.cluster),
            PrunePolicy::WarnOnly,
            result.list_markers,
        ));
    }

    if result.has_diff() {
        out.push_str(&render::render_text(&result.doc));
    } else {
        let _ = writeln!(out, "{}", output::green("No differences found."));
        out.push_str(&render::render_drift_text(&result.doc));
    }
    out
}

fn markdown_output(result: &DiffResult) -> String {
    // Share the package-level Markdown renderer with the deploy modal and CI PR comments.
    let mut out = plan::render_package_diff_markdown(&result.packages).replacen(
        "### kix diff",
        &format!("### {}", result.command),
        1,
    );

    if !result.migration_pairs.is_empty() {
        let _ = writeln!(
            out,
            "{}",
            crate::plan::migrations::diff_markdown(&crate::plan::migrations::of_pairs(
                &result.migration_pairs
            ))
        );
    }

    if result.has_diff() {
        out.push_str(&render::render_markdown(&result.doc));
    } else {
        out.push_str("No differences found.\n");
        let warnings = render::render_warnings_markdown(&result.doc);
        if !warnings.is_empty() {
            out.push('\n');
            out.push_str(&warnings);
        }
        let drift = render::render_drift_markdown(&result.doc);
        if !drift.is_empty() {
            out.push('\n');
            out.push_str(&drift);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use kix::cluster::revision::RevisionImport;
    use kix::eval::store_graph::ResourceNode;
    use kix::plan::document::PruneFate;
    use kube::api::DynamicObject;
    use serde_json::json;

    /// Against the live cluster, an object the build does not change shows no
    /// change although the API server dropped its `value: ""`. An edit made
    /// with `kubectl edit` shows under drift, in the text output too, with
    /// no deployed build on this machine.
    #[test]
    fn a_live_diff_shows_an_unchanged_object_only_as_drift() {
        let hash = "d".repeat(32);
        let path = format!("/nix/store/{hash}-k8s-Deployment-web");
        let container = |image: &str, value: bool| {
            let mut env = json!({"name": "EXAMPLE_PULL_SECRET"});
            if value {
                env["value"] = json!("");
            }
            json!({"name": "web", "image": image, "env": [env]})
        };
        let mut new = StoreGraph::empty("c");
        new.resources.insert(
            path.clone().into(),
            ResourceNode {
                store_path: path.into(),
                manifest: json!({
                    "apiVersion": "apps/v1", "kind": "Deployment",
                    "metadata": {"name": "web", "namespace": "app",
                                 "annotations": {keys::IDENTITY_HASH: hash}},
                    "spec": {"template": {"spec": {"containers": [container("web:1", true)]}}},
                }),
            },
        );
        let mut live: DynamicObject = serde_json::from_value(json!({
            "apiVersion": "apps/v1", "kind": "Deployment",
            "metadata": {
                "name": "web", "namespace": "app",
                "annotations": {keys::IDENTITY_HASH: hash, keys::APPLIED_HASH: "stamp"},
                "managedFields": [
                    {"manager": "kix", "operation": "Apply", "fieldsV1": {
                        "f:metadata": {"f:annotations": {format!("f:{}", keys::IDENTITY_HASH): {}}},
                        "f:spec": {"f:template": {"f:spec": {"f:containers": {
                            "k:{\"name\":\"web\"}": {".": {}, "f:name": {}, "f:env": {
                                "k:{\"name\":\"EXAMPLE_PULL_SECRET\"}": {
                                    ".": {}, "f:name": {}, "f:value": {}
                                }
                            }}
                        }}}}
                    }},
                    {"manager": "kubectl-edit", "operation": "Update", "fieldsV1": {
                        "f:spec": {"f:template": {"f:spec": {"f:containers": {
                            "k:{\"name\":\"web\"}": {"f:image": {}}
                        }}}}
                    }},
                ],
            },
            "spec": {"template": {"spec": {"containers": [container("web:2", false)]}}},
        }))
        .unwrap();
        // The sweep puts `kind` and `apiVersion` back into the data, as here.
        live.data["kind"] = json!("Deployment");
        live.data["apiVersion"] = json!("apps/v1");

        // The current record `r` applied the build's Deployment, and holds
        // its applied hash, which the edit since changed.
        let applied = {
            use kix::cluster::revision::{
                Revision, RevisionMap, RevisionObject, RevisionSpec, Slot,
            };
            let built = &new.resources.values().next().unwrap().manifest;
            let object = RevisionObject::of_manifest(built);
            let mut revision = Revision::new(RevisionSpec::new(
                "a",
                Slot::ClusterLevel,
                vec![object.clone()],
            ));
            revision.applied.insert(object.hash, "stamp".into());
            let record = activation::Record {
                name: "r".into(),
                phase: "Active".into(),
                revisions: Some(Ok(RevisionMap {
                    instances: Default::default(),
                    cluster_level: revision.name.clone(),
                    kept_orphans: None,
                })),
                ..Default::default()
            };
            AppliedHashes::of([&record], [&revision])
        };
        let manifests = owned_view::kix_owned_manifests_against(
            [live.clone()],
            &new.manifests_by_hash(),
            &applied,
            &FieldManager::unmigrated("a"),
        );
        let old = StoreGraph::synthesize(&manifests, &new);
        let no_fieldset = {
            let mut o = live.clone();
            o.metadata.managed_fields = None;
            o
        };
        let record: DynamicObject = serde_json::from_value(json!({
            "apiVersion": keys::API_VERSION, "kind": lifecycle::RECORD_KIND,
            "metadata": {"name": "c-1", "annotations": {keys::IDENTITY_HASH: "r"}},
        }))
        .unwrap();
        let mut other = live.clone();
        other.metadata.name = Some("other".into());
        let (drifted, drift_unchecked) = check_drift(
            &[live, other, no_fieldset, record]
                .map(|o| Observed::read(o, &FieldManager::unmigrated("a"))),
            &applied,
            &FieldManager::unmigrated("a"),
            Some("r"),
        );
        assert_eq!((drifted.len(), drift_unchecked), (1, 2));
        let side = OldSide::Live(Box::new(LiveSide {
            manifests,
            namespaceless: Vec::new(),
            current: None,
            deployed: None,
            imports: Vec::new(),
            unrecorded: Vec::new(),
            instances: Instances::default(),
            leaving: Vec::new(),
            manager: FieldManager::unmigrated("a"),
            drifted,
            drift_unchecked,
            deployed_as_new: [ResourceId::new("apps", "Deployment", "app", "web")].into(),
            orphans: Vec::new(),
            markers: HashSet::new(),
            connection: Some(Connection::InCluster),
            left_behind: HashMap::new(),
            data: HashMap::new(),
            keep: Default::default(),
            replaces: Vec::new(),
        }));
        let result = diff_graphs(&old, &new, &side, Detail::Plain);

        assert!(!result.has_diff(), "{}", result.doc.to_json());
        let drift = result.doc.drift.items();
        assert_eq!(drift.len(), 1);
        assert_eq!(drift[0].path, "$.spec.template.spec.containers[web].image");
        let text = render::render_drift_text(&result.doc);
        assert!(text.contains("Deployment.apps/web@app"), "{text}");
        assert!(
            text.contains("2 object(s) not checked for drift: Kix has no recorded applied hash"),
            "{text}"
        );
        assert!(
            text.contains("ownership conflict with kubectl-edit"),
            "{text}"
        );
        let markdown = render::render_drift_markdown(&result.doc);
        assert!(
            markdown.contains("2 object(s) not checked for drift"),
            "{markdown}"
        );
        assert!(
            text.contains("\"web:2\" live, \"web:1\" in deployed build, set by kubectl-edit"),
            "{text}"
        );
    }

    /// A Job an earlier deploy left on the cluster is in neither the build
    /// nor the deployed build. `kix plan --read-only` lists it as an orphan
    /// the deploy keeps, as `kix plan` does, and finds no change.
    #[test]
    fn a_live_diff_lists_an_object_an_earlier_deploy_left_only_as_an_orphan() {
        use kix::eval::package_index::FORMAT;
        let manifest = |kind: &str, name: &str, hash: &str| {
            json!({
                "apiVersion": "v1", "kind": kind,
                "metadata": {"name": name, "namespace": "app",
                             "annotations": {keys::IDENTITY_HASH: hash}},
            })
        };
        let web = manifest("ConfigMap", "web", &"d".repeat(32));
        let mut new = StoreGraph::empty("c");
        let path = format!("/nix/store/{}-k8s-ConfigMap-web", "d".repeat(32));
        new.resources.insert(
            path.clone().into(),
            ResourceNode {
                store_path: path.into(),
                manifest: web.clone(),
            },
        );
        let deployed = RecordPackageIndex {
            format: FORMAT,
            packages: Default::default(),
            cluster_level: vec!["d".repeat(32), "r".repeat(32)],
            names: Default::default(),
            groups: None,
            imports: Default::default(),
        };
        let left = manifest("Job", "bootstrap-old", &"j".repeat(32));
        let removed = manifest("ConfigMap", "removed", &"r".repeat(32));
        let mut live = LiveSide {
            manifests: vec![web, left, removed],
            namespaceless: Vec::new(),
            current: None,
            deployed: None,
            imports: Vec::new(),
            unrecorded: Vec::new(),
            instances: Instances::default(),
            leaving: Vec::new(),
            manager: FieldManager::unmigrated("a"),
            drifted: Vec::new(),
            drift_unchecked: 0,
            deployed_as_new: HashSet::new(),
            orphans: Vec::new(),
            markers: HashSet::new(),
            connection: Some(Connection::InCluster),
            left_behind: HashMap::new(),
            data: HashMap::new(),
            keep: Default::default(),
            replaces: Vec::new(),
        };
        live.set_aside_left_earlier(&new, Some(&deployed));
        let names = |ids: &[ResourceId]| ids.iter().map(|r| r.name.clone()).collect::<Vec<_>>();
        assert_eq!(names(&live.orphans), ["removed", "bootstrap-old"]);
        let compared: Vec<_> = live.manifests.iter().map(ResourceId::from_value).collect();
        assert_eq!(names(&compared), ["web", "removed"]);

        live.manifests
            .retain(|m| m["metadata"]["name"] != "removed");
        let old = StoreGraph::synthesize(&live.manifests, &new);
        let result = diff_graphs(&old, &new, &OldSide::Live(Box::new(live)), Detail::Plain);
        assert!(!result.has_diff(), "{}", result.doc.to_json());
        let prune: Vec<_> = result.doc.prune.items().iter().map(|p| p.fate).collect();
        assert_eq!(prune, [PruneFate::KeptWarnOnly, PruneFate::KeptWarnOnly]);
    }

    /// A PVC the deployed build has and one an earlier deploy left both
    /// hold data, and both are marked, in text and in JSON.
    #[test]
    fn a_live_diff_marks_every_orphan_that_holds_data() {
        use kix::eval::package_index::FORMAT;
        let pvc = |name: &str, hash: &str| {
            json!({
                "apiVersion": "v1", "kind": "PersistentVolumeClaim",
                "metadata": {"name": name, "namespace": "app",
                             "annotations": {keys::IDENTITY_HASH: hash,
                                             keys::HOLDS_DATA: "true"}},
                "spec": {"resources": {"requests": {"storage": "1Gi"}}},
            })
        };
        let new = StoreGraph::empty("c");
        let deployed = RecordPackageIndex {
            format: FORMAT,
            packages: Default::default(),
            cluster_level: vec!["r".repeat(32)],
            names: Default::default(),
            groups: None,
            imports: Default::default(),
        };
        let mut live = live_of(vec![
            pvc("removed", &"r".repeat(32)),
            pvc("left-earlier", &"l".repeat(32)),
        ]);
        live.set_aside_left_earlier(&new, Some(&deployed));
        let compared: Vec<_> = live.manifests.iter().map(ResourceId::from_value).collect();
        assert_eq!(compared.len(), 1, "{compared:?}");
        let old = StoreGraph::synthesize(&live.manifests, &new);
        let result = diff_graphs(&old, &new, &OldSide::Live(Box::new(live)), Detail::Plain);
        let marked: Vec<_> = result
            .doc
            .prune
            .items()
            .iter()
            .map(|p| (p.resource.as_str(), p.holds_data))
            .collect();
        assert_eq!(
            marked,
            [
                ("PersistentVolumeClaim/left-earlier@app", true),
                ("PersistentVolumeClaim/removed@app", true)
            ]
        );
        let text = text_output(&result);
        assert!(text.contains("(2 hold data)"), "{text}");
        assert!(
            text.contains("PersistentVolumeClaim/left-earlier@app  (holds data)"),
            "{text}"
        );
    }

    /// An import marker an older Kix applied is an orphan. The plan
    /// document marks its prune entry as an import marker, and the text
    /// gives the markers one line apart from the other orphans.
    #[test]
    fn a_live_diff_marks_an_import_marker_an_older_kix_left() {
        let marker = json!({
            "apiVersion": keys::API_VERSION, "kind": "PackageInstance",
            "metadata": {"name": "secret-ref-db", "namespace": "app",
                         "annotations": {keys::MODE: "import",
                                         keys::IDENTITY_HASH: "m".repeat(32)}},
        });
        let removed = json!({
            "apiVersion": "v1", "kind": "ConfigMap",
            "metadata": {"name": "removed", "namespace": "app",
                         "annotations": {keys::IDENTITY_HASH: "r".repeat(32)}},
        });
        let new = StoreGraph::empty("c");
        let mut live = LiveSide {
            manifests: vec![marker, removed],
            namespaceless: Vec::new(),
            current: None,
            deployed: None,
            imports: Vec::new(),
            unrecorded: Vec::new(),
            instances: Instances::default(),
            leaving: Vec::new(),
            manager: FieldManager::unmigrated("a"),
            drifted: Vec::new(),
            drift_unchecked: 0,
            deployed_as_new: HashSet::new(),
            orphans: Vec::new(),
            markers: HashSet::new(),
            connection: Some(Connection::InCluster),
            left_behind: HashMap::new(),
            data: HashMap::new(),
            keep: Default::default(),
            replaces: Vec::new(),
        };
        live.set_aside_left_earlier(&new, None);
        let old = StoreGraph::synthesize(&live.manifests, &new);
        let result = diff_graphs(&old, &new, &OldSide::Live(Box::new(live)), Detail::Plain);
        let marked: Vec<_> = result
            .doc
            .prune
            .items()
            .iter()
            .map(|p| (p.resource.as_str(), p.import_marker))
            .collect();
        let marker = format!(
            "PackageInstance.{}/secret-ref-db@app",
            kix::manifest::keys::GROUP
        );
        assert_eq!(
            marked,
            [("ConfigMap/removed@app", false), (marker.as_str(), true)]
        );
        let text = text_output(&result);
        assert!(text.contains("- ConfigMap/removed@app"), "{text}");
        assert!(
            text.contains("1 unused import marker(s) from an earlier version of Kix, still on"),
            "{text}"
        );
        assert!(!text.contains("PackageInstance"), "{text}");
        assert!(!text.contains("secret-ref-db"), "{text}");
    }

    /// Return a build of cluster `c` with a Namespace at cluster level and a
    /// package `app/web` that holds a ConfigMap and a Deployment running
    /// `image`. Each manifest carries the graph notes a build stamps. The
    /// ConfigMap is left out when `with_config` is false.
    fn web_build(image: &str, with_config: bool) -> StoreGraph {
        use kix::eval::store_graph::PackageNode;
        use kix::manifest::lifecycle::PACKAGE_INSTANCE_KIND;
        let hash = |seed: &str| {
            use std::hash::{Hash, Hasher};
            let mut hasher = std::collections::hash_map::DefaultHasher::new();
            seed.hash(&mut hasher);
            format!("{:032x}", hasher.finish())
        };
        let mut graph = StoreGraph::empty("c");
        let mut add = |kind: &str, name: &str, mut manifest: Value, seed: &str| {
            let h = hash(seed);
            manifest["metadata"]["annotations"][keys::IDENTITY_HASH] = json!(h);
            let path: std::path::PathBuf = format!("/nix/store/{h}-k8s-{kind}-{name}").into();
            graph.resources.insert(
                path.clone(),
                ResourceNode {
                    store_path: path.clone(),
                    manifest,
                },
            );
            path
        };
        let stamped = |mut m: Value| {
            m["metadata"]["annotations"][keys::PACKAGE] = json!("web");
            m["metadata"]["annotations"][keys::PACKAGE_NAMESPACE] = json!("app");
            m
        };
        add(
            "Namespace",
            "app",
            json!({"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "app"}}),
            "ns",
        );
        let mut resources = Vec::new();
        let config_seed = "config";
        if with_config {
            resources.push(add(
                "ConfigMap",
                "web",
                stamped(json!({
                    "apiVersion": "v1", "kind": "ConfigMap",
                    "metadata": {"name": "web", "namespace": "app"},
                    "data": {"greeting": "hello"},
                })),
                config_seed,
            ));
        }
        let mut deployment = stamped(json!({
            "apiVersion": "apps/v1", "kind": "Deployment",
            "metadata": {"name": "web", "namespace": "app",
                         "annotations": {keys::READINESS: "rollout"}},
            "spec": {"template": {"spec": {"containers": [{"name": "web", "image": image}]}}},
        }));
        if with_config {
            deployment["metadata"]["annotations"][keys::DEPENDS_ON] = json!(hash(config_seed));
        }
        resources.push(add(
            "Deployment",
            "web",
            deployment,
            &format!("deploy-{image}-{with_config}"),
        ));
        let instance = add(
            PACKAGE_INSTANCE_KIND,
            "web",
            stamped(json!({
                "apiVersion": keys::API_VERSION, "kind": PACKAGE_INSTANCE_KIND,
                "metadata": {"name": "web", "namespace": "app"},
                "spec": {"instanceName": "web", "namespaceName": "app", "version": "1"},
            })),
            &format!("instance-{image}-{with_config}"),
        );
        for path in &resources {
            graph.resource_owner.insert(path.clone(), instance.clone());
        }
        graph.packages.insert(
            instance.clone(),
            PackageNode {
                store_path: instance,
                instance_name: "web".into(),
                namespace: "app".into(),
                version: Some("1".into()),
                lifecycle: None,
                resource_paths: resources,
                cross_deps: Vec::new(),
            },
        );
        graph
    }

    /// Return the objects `kix snapshot` writes for a cluster that a deploy
    /// of `build` left: each manifest as Kix sends it, without the graph
    /// notes.
    fn snapshot_of(build: &StoreGraph) -> Vec<Value> {
        build
            .resources
            .values()
            .map(|n| kix::manifest::sent::of(&n.manifest).into_owned())
            .collect()
    }

    /// Return the manifests of `build` as they are, graph notes included, as
    /// `kix export --with-kix-metadata` or a snapshot of a cluster an older
    /// Kix deployed writes them.
    fn annotated_of(build: &StoreGraph) -> Vec<Value> {
        build
            .resources
            .values()
            .map(|n| n.manifest.clone())
            .collect()
    }

    fn diff_from_dir(saved: &[Value], new: &StoreGraph) -> DiffResult {
        let old = StoreGraph::synthesize(saved, new);
        diff_graphs(&old, new, &OldSide::Manifests, Detail::Plain)
    }

    /// A snapshot carries no graph notes, because Kix no longer sends them.
    /// Compared with the build that was deployed, it shows no difference.
    #[test]
    fn a_snapshot_without_graph_notes_compares_clean_with_its_build() {
        let new = web_build("web:1", true);
        let snapshot = snapshot_of(&new);
        assert!(
            snapshot
                .iter()
                .all(|m| keys::get(m, keys::IDENTITY_HASH).is_none())
        );
        let result = diff_from_dir(&snapshot, &new);
        assert!(!result.has_diff(), "{}", result.doc.to_json());
        assert_eq!(result.packages.unchanged, 1);
    }

    /// A field the new build changes shows as one change of one resource.
    #[test]
    fn a_snapshot_shows_a_changed_field_as_one_change() {
        let snapshot = snapshot_of(&web_build("web:1", true));
        let new = web_build("web:2", true);
        let result = diff_from_dir(&snapshot, &new);
        assert!(result.has_diff());
        assert!(result.packages.cluster_level.is_none());
        let [change] = result.packages.changed.as_slice() else {
            panic!("{}", result.doc.to_json());
        };
        assert_eq!(change.key, "app/web");
        let paths: Vec<_> = change
            .resource_diffs
            .iter()
            .flat_map(|(id, diffs)| diffs.iter().map(move |d| (id.kind.clone(), d.path.clone())))
            .collect();
        assert_eq!(
            paths,
            [(
                "Deployment".to_string(),
                "$.spec.template.spec.containers[web].image".to_string()
            )]
        );
        assert!(change.added_resources.is_empty() && change.removed_resources.is_empty());
    }

    /// An object the new build no longer makes shows as removed from the
    /// package the new build puts the rest of it in.
    #[test]
    fn a_snapshot_shows_an_object_the_build_dropped_as_removed() {
        let snapshot = snapshot_of(&web_build("web:1", true));
        let new = web_build("web:1", false);
        let result = diff_from_dir(&snapshot, &new);
        assert!(result.has_diff());
        let removed: Vec<_> = result
            .packages
            .changed
            .iter()
            .chain(&result.packages.cluster_level)
            .flat_map(|c| c.removed_resources.iter().map(|r| r.kind.clone()))
            .collect();
        assert_eq!(removed, ["ConfigMap"], "{}", result.doc.to_json());
        let changed: usize = result
            .packages
            .changed
            .iter()
            .map(|c| c.resource_diffs.len())
            .sum();
        assert_eq!(changed, 0, "{}", result.doc.to_json());
    }

    /// A directory whose manifests carry the graph notes compares as before:
    /// clean against its own build, and one change against a changed build.
    #[test]
    fn an_annotated_directory_still_compares_by_identity_hash() {
        let old = web_build("web:1", true);
        let saved = annotated_of(&old);
        let result = diff_from_dir(&saved, &old);
        assert!(!result.has_diff(), "{}", result.doc.to_json());

        let result = diff_from_dir(&saved, &web_build("web:2", true));
        let diffs: usize = result
            .packages
            .changed
            .iter()
            .map(|c| c.resource_diffs.len())
            .sum();
        assert_eq!(diffs, 1, "{}", result.doc.to_json());
        assert!(result.packages.cluster_level.is_none());
    }

    /// A build of cluster `c` with one claim, whose storage class is `class`.
    fn claim_build(class: &str) -> StoreGraph {
        let note = json!({
            "version": 1,
            "fields": { "spec.storageClassName": { "hash": class, "owned": "none" } },
            "losesData": true,
        });
        let claim = json!({
            "apiVersion": "v1",
            "kind": "PersistentVolumeClaim",
            "metadata": {
                "name": "data",
                "namespace": "app",
                "annotations": {
                    (keys::IDENTITY_HASH): class,
                    (keys::FIXED_FIELDS): note.to_string(),
                },
            },
            "spec": { "storageClassName": class },
        });
        let path: std::path::PathBuf = format!("/nix/store/{class}-claim").into();
        let mut graph = StoreGraph::empty("c");
        graph.resources.insert(
            path.clone(),
            ResourceNode {
                store_path: path,
                manifest: claim,
            },
        );
        graph
    }

    /// Two builds say which objects a deploy deletes and creates again, and
    /// which of those lose their data, as a comparison with the cluster does.
    #[test]
    fn a_diff_of_two_builds_names_an_object_that_would_lose_its_data() {
        let (old, new) = (claim_build("slow"), claim_build("fast"));
        let result = diff_graphs(&old, &new, &OldSide::Build, Detail::Plain);
        let [replaced] = result.packages.replaces.as_slice() else {
            panic!("{:?}", result.packages.replaces);
        };
        assert_eq!(replaced.fields, ["spec.storageClassName"]);
        assert!(replaced.loses_data);
        let [migration] = result.migration_pairs.as_slice() else {
            panic!("{:?}", result.migration_pairs);
        };
        assert_eq!(migration.replaced, ["spec.storageClassName"]);
        assert!(text_output(&result).contains("spec.storageClassName"));

        let same = diff_graphs(&old, &old, &OldSide::Build, Detail::Plain);
        assert!(same.packages.replaces.is_empty() && same.migration_pairs.is_empty());
    }

    /// Return a build of cluster `c` whose Activation record is `record`,
    /// with a package `app/web` that holds a Secret with `password` and a
    /// Deployment whose container sets an environment variable to `""`.
    fn secret_build(record: &str, password: &str) -> StoreGraph {
        use base64::Engine as _;
        use kix::eval::store_graph::PackageNode;
        use kix::manifest::lifecycle::PACKAGE_INSTANCE_KIND;
        let mut graph = StoreGraph::empty("c");
        let mut add = |mut m: Value| {
            m["metadata"]["labels"]["app.kubernetes.io/managed-by"] = json!("kix");
            let h = {
                use std::hash::{Hash, Hasher};
                let mut hasher = std::collections::hash_map::DefaultHasher::new();
                m.to_string().hash(&mut hasher);
                format!("{:032x}", hasher.finish())
            };
            m["metadata"]["annotations"][keys::IDENTITY_HASH] = json!(h);
            let id = ResourceId::from_value(&m);
            let path: std::path::PathBuf =
                format!("/nix/store/{h}-k8s-{}-{}", id.kind, id.name).into();
            graph.resources.insert(
                path.clone(),
                ResourceNode {
                    store_path: path.clone(),
                    manifest: m,
                },
            );
            path
        };
        let stamped = |mut m: Value| {
            m["metadata"]["annotations"][keys::PACKAGE] = json!("web");
            m["metadata"]["annotations"][keys::PACKAGE_NAMESPACE] = json!("app");
            m
        };
        add(json!({
            "apiVersion": keys::API_VERSION, "kind": lifecycle::RECORD_KIND,
            "metadata": {"name": record, "labels": {(keys::CLUSTER_LABEL): "c"}},
        }));
        let secret = add(stamped(json!({
            "apiVersion": "v1", "kind": "Secret",
            "metadata": {"name": "web", "namespace": "app"},
            "data": {"password": base64::engine::general_purpose::STANDARD.encode(password)},
        })));
        let deployment = add(stamped(json!({
            "apiVersion": "apps/v1", "kind": "Deployment",
            "metadata": {"name": "web", "namespace": "app"},
            "spec": {"template": {"spec": {"containers": [{
                "name": "web", "image": "web:1",
                "env": [{"name": "EMPTY", "value": ""}],
            }]}}},
        })));
        let instance = add(stamped(json!({
            "apiVersion": keys::API_VERSION, "kind": PACKAGE_INSTANCE_KIND,
            "metadata": {"name": "web", "namespace": "app"},
            "spec": {"instanceName": "web", "namespaceName": "app", "version": "1"},
        })));
        // An import marker at cluster level. Kix writes no object for it, and
        // the revision lists it under `imports`.
        add(json!({
            "apiVersion": keys::API_VERSION, "kind": PACKAGE_INSTANCE_KIND,
            "metadata": {"name": "platform-dns", "namespace": "kube-system",
                         "annotations": {keys::MODE: "import"}},
        }));
        let resources = vec![secret, deployment];
        for path in &resources {
            graph.resource_owner.insert(path.clone(), instance.clone());
        }
        graph.packages.insert(
            instance.clone(),
            PackageNode {
                store_path: instance,
                instance_name: "web".into(),
                namespace: "app".into(),
                version: Some("1".into()),
                lifecycle: None,
                resource_paths: resources,
                cross_deps: Vec::new(),
            },
        );
        graph
    }

    /// Return a fake API server holding Kix cluster `c` as a deploy of
    /// `build` left it. Kix applied each object with server-side apply. The
    /// API server then dropped the empty environment value and defaulted
    /// fields Kix does not own, and Kix recorded the applied hash of what
    /// the server stored in the revisions of the current record.
    async fn deployed(build: &StoreGraph) -> kix::cluster::fake_api::FakeApi {
        use kix::cluster::fake_api::FakeApi;
        use kix::cluster::revision::{RevisionMap, RevisionSet};
        use kube::api::{Api, ApiResource, GroupVersionKind, Patch, PatchParams};
        let manager = FieldManager::of("c");
        let applying = FakeApi::new([]);
        applying.track_owners();
        let objects: Vec<&Value> = build
            .resources
            .values()
            .map(|n| &n.manifest)
            .filter(|m| !lifecycle::is_record(m) && !lifecycle::is_marker(m))
            .collect();
        for m in &objects {
            let id = ResourceId::from_value(m);
            let (group, version) = match m["apiVersion"].as_str().unwrap().split_once('/') {
                Some((g, v)) => (g, v),
                None => ("", m["apiVersion"].as_str().unwrap()),
            };
            let resource = ApiResource::from_gvk(&GroupVersionKind::gvk(group, version, &id.kind));
            let api: Api<DynamicObject> =
                Api::namespaced_with(applying.client(), &id.namespace, &resource);
            api.patch(
                &id.name,
                &PatchParams::apply(manager.name()),
                &Patch::Apply(&*kix::manifest::sent::of(m)),
            )
            .await
            .unwrap();
        }
        applying.patch_object("Deployment", "web", |d| {
            let container = &mut d["spec"]["template"]["spec"]["containers"][0];
            container["env"][0].as_object_mut().unwrap().remove("value");
            container["imagePullPolicy"] = json!("IfNotPresent");
            d["spec"]["progressDeadlineSeconds"] = json!(600);
        });

        let applied: HashMap<ResourceId, String> = objects
            .iter()
            .map(|m| {
                let id = ResourceId::from_value(m);
                let live = applying.object(&id.kind, &id.name).unwrap();
                let obj: DynamicObject = serde_json::from_value(live).unwrap();
                let hash = kix::cluster::fieldsv1::applied_content_hash(&obj, &manager).unwrap();
                (id, hash)
            })
            .collect();
        let mut set = RevisionSet::of("c", build);
        for revision in set.instances.values_mut().chain([&mut set.cluster_level]) {
            for object in &revision.spec.objects {
                if let Some(hash) = applied.get(&object.resource_id()) {
                    revision.applied.insert(object.hash.clone(), hash.clone());
                }
            }
        }
        let stored: Vec<Value> = objects
            .iter()
            .map(|m| {
                let id = ResourceId::from_value(m);
                applying.object(&id.kind, &id.name).unwrap()
            })
            .collect();
        let map = RevisionMap::of(&set);
        let mut record = build
            .resources
            .values()
            .map(|n| n.manifest.clone())
            .find(lifecycle::is_record)
            .unwrap();
        record["status"] = json!({"phase": "Active", "revisions": map.to_value()});
        let name = record["metadata"]["name"].clone();
        let head = json!({
            "apiVersion": keys::API_VERSION, "kind": kix::cluster::head::KIND,
            "metadata": {"name": "c"},
            "status": {"current": name, "generation": 1},
        });
        let revisions: Vec<Value> = set
            .all()
            .map(kix::cluster::tenancy_fixture::revision_value)
            .collect();
        FakeApi::new(stored.into_iter().chain([record, head]).chain(revisions))
    }

    /// Write the snapshot `kix snapshot` takes of Kix cluster `c` on `api`
    /// into a new directory.
    async fn snapshot_of_api(api: &kix::cluster::fake_api::FakeApi) -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        let sweep = super::super::snapshot::sweep_cluster(&api.client(), "c")
            .await
            .unwrap();
        super::super::snapshot::write_snapshot(dir.path(), "c", sweep).unwrap();
        dir
    }

    fn diff_from_snapshot(dir: &std::path::Path, new: &StoreGraph) -> DiffResult {
        let saved = Snapshot::read(dir).unwrap().expect("a state file");
        let (old, side) = snapshot_side(&saved, new);
        diff_graphs(&old, new, &side, Detail::Plain)
    }

    /// A snapshot taken right after a deploy compares clean with the build,
    /// although it holds a Secret and objects the API server changed when
    /// it stored them. No file of the snapshot holds the Secret's value.
    #[tokio::test]
    async fn a_snapshot_with_a_secret_and_server_defaults_compares_clean() {
        use base64::Engine as _;
        let build = secret_build("c-1", "hunter2");
        let api = deployed(&build).await;
        let dir = snapshot_of_api(&api).await;

        let encoded = base64::engine::general_purpose::STANDARD.encode("hunter2");
        let mut files = 0;
        for entry in walk(dir.path()) {
            let text = std::fs::read_to_string(&entry).unwrap();
            assert!(
                !text.contains("hunter2") && !text.contains(&encoded),
                "{} holds the Secret's value",
                entry.display()
            );
            files += 1;
        }
        assert!(dir.path().join(kix::cluster::snapshot::STATE_FILE).exists());
        assert!(files > 2, "{files}");

        let result = diff_from_snapshot(dir.path(), &build);
        assert!(!result.has_diff(), "{}", result.doc.to_json());
        assert!(
            result.doc.drift.items().is_empty(),
            "{}",
            result.doc.to_json()
        );

        // Without the state file, as in a snapshot an older Kix took, the
        // saved views alone cannot show that Kix applied these objects.
        std::fs::remove_file(dir.path().join(kix::cluster::snapshot::STATE_FILE)).unwrap();
        assert!(Snapshot::read(dir.path()).unwrap().is_none());
        let views: Vec<Value> = load_manifests_from_dir(dir.path())
            .unwrap()
            .into_iter()
            .map(|(_, v)| v)
            .collect();
        assert!(diff_from_dir(&views, &build).has_diff());
    }

    /// A snapshot holds no object for an import marker the current
    /// record's revision lists under `imports`, because Kix writes none. The
    /// comparison takes the marker as the build has it, and does not list it
    /// as an object that left the build.
    #[tokio::test]
    async fn a_snapshot_lists_no_import_a_revision_lists_as_left_the_build() {
        let build = secret_build("c-1", "hunter2");
        let api = deployed(&build).await;
        assert!(
            api.object(lifecycle::PACKAGE_INSTANCE_KIND, "platform-dns")
                .is_none()
        );
        let dir = snapshot_of_api(&api).await;

        let result = diff_from_snapshot(dir.path(), &build);
        assert!(!result.has_diff(), "{}", result.doc.to_json());
        assert!(result.orphans.is_empty(), "{:?}", result.orphans);
        assert!(result.doc.prune.items().is_empty());
        let text = text_output(&result);
        assert!(!text.contains("left the build"), "{text}");
        assert!(!text.contains("platform-dns"), "{text}");
    }

    /// A build that changes the Secret shows the Secret changed, and
    /// nothing else of the package.
    #[tokio::test]
    async fn a_snapshot_shows_a_secret_the_build_changes() {
        let api = deployed(&secret_build("c-1", "hunter2")).await;
        let dir = snapshot_of_api(&api).await;

        let result = diff_from_snapshot(dir.path(), &secret_build("c-2", "hunter3"));
        let changed: Vec<_> = result
            .packages
            .changed
            .iter()
            .flat_map(|c| &c.resource_diffs)
            .flat_map(|(id, diffs)| diffs.iter().map(move |d| (id.kind.clone(), d.path.clone())))
            .collect();
        assert_eq!(
            changed,
            [("Secret".to_string(), "$.data.password".to_string())],
            "{}",
            result.doc.to_json()
        );
        let text = result.doc.to_json().to_string();
        assert!(!text.contains("hunter2"), "{text}");
        let footer = render::render_text(&result.doc);
        assert!(
            footer.contains("comparing against a saved snapshot or manifest directory"),
            "{footer}"
        );
        assert!(!footer.contains("comparison with the cluster."), "{footer}");
    }

    fn walk(dir: &std::path::Path) -> Vec<std::path::PathBuf> {
        let mut found = Vec::new();
        for entry in std::fs::read_dir(dir).unwrap() {
            let path = entry.unwrap().path();
            if path.is_dir() {
                found.extend(walk(&path));
            } else {
                found.push(path);
            }
        }
        found
    }

    /// A build of one ConfigMap and the import marker `platform-dns`, the
    /// manifests of both, and the index a deploy of the build by this Kix
    /// writes: it names both and lists the marker under `imports`.
    fn build_with_import() -> (StoreGraph, Value, Value, RecordPackageIndex) {
        use kix::eval::package_index::{FORMAT, ObjectName};
        let web = json!({
            "apiVersion": "v1", "kind": "ConfigMap",
            "metadata": {"name": "web", "namespace": "app",
                         "annotations": {keys::IDENTITY_HASH: "d".repeat(32)}},
        });
        let marker = json!({
            "apiVersion": keys::API_VERSION, "kind": "PackageInstance",
            "metadata": {"name": "platform-dns", "namespace": "kube-system",
                         "annotations": {keys::MODE: "import",
                                         keys::IDENTITY_HASH: "m".repeat(32)}},
        });
        let mut new = StoreGraph::empty("c");
        for (m, hash, name) in [(&web, 'd', "ConfigMap-web"), (&marker, 'm', "platform-dns")] {
            let path = format!("/nix/store/{}-k8s-{name}", hash.to_string().repeat(32));
            new.resources.insert(
                path.clone().into(),
                ResourceNode {
                    store_path: path.into(),
                    manifest: m.clone(),
                },
            );
        }
        let entry = |m: &Value| {
            let rid = ResourceId::from_value(m);
            (kix::manifest::hash::object_hash(m), rid)
        };
        let (web_hash, web_rid) = entry(&web);
        let (marker_hash, marker_rid) = entry(&marker);
        let deployed = RecordPackageIndex {
            format: FORMAT,
            packages: Default::default(),
            cluster_level: vec![web_hash.clone(), marker_hash.clone()],
            names: [
                (web_hash.clone(), ObjectName::of(&web_rid)),
                (marker_hash.clone(), ObjectName::of(&marker_rid)),
            ]
            .into(),
            groups: Some([(marker_hash.clone(), marker_rid.group.clone())].into()),
            imports: [marker_hash].into(),
        };
        (new, web, marker, deployed)
    }

    fn live_of(manifests: Vec<Value>) -> LiveSide {
        LiveSide {
            manifests,
            namespaceless: Vec::new(),
            current: None,
            deployed: None,
            imports: Vec::new(),
            unrecorded: Vec::new(),
            instances: Instances::default(),
            leaving: Vec::new(),
            manager: FieldManager::unmigrated("a"),
            drifted: Vec::new(),
            drift_unchecked: 0,
            deployed_as_new: HashSet::new(),
            orphans: Vec::new(),
            markers: HashSet::new(),
            connection: Some(Connection::InCluster),
            left_behind: HashMap::new(),
            data: HashMap::new(),
            keep: Default::default(),
            replaces: Vec::new(),
        }
    }

    /// This Kix writes no object for an import marker and lists it in the
    /// revision's `imports`. Straight after such a deploy, `kix plan
    /// --read-only` finds no change and does not list the marker as an
    /// object that left the build.
    #[test]
    fn a_live_diff_lists_no_import_a_revision_lists_as_left_the_build() {
        let (new, web, marker, deployed) = build_with_import();
        let mut live = live_of(vec![web]);
        live.imports = vec![RevisionImport::of_marker(&marker, Vec::new())];
        live.set_aside_left_earlier(&new, Some(&deployed));
        assert!(live.orphans.is_empty(), "{:?}", live.orphans);

        let old = live.old_graph(&new, Some(&deployed));
        let result = diff_graphs(&old, &new, &OldSide::Live(Box::new(live)), Detail::Plain);
        assert!(!result.has_diff(), "{}", result.doc.to_json());
        assert!(result.orphans.is_empty(), "{:?}", result.orphans);
        assert!(result.doc.prune.items().is_empty());
        let text = text_output(&result);
        assert!(!text.contains("left the build"), "{text}");
    }

    /// Return the live side of a cluster whose deployed build had
    /// `build_with_import`'s marker with another target name, and the
    /// comparison of it with that build. `recorded` says whether the
    /// marker's revision recorded its manifest.
    fn diff_with_changed_import(recorded: bool) -> DiffResult {
        let (new, web, marker, deployed) = build_with_import();
        let mut old_marker = marker.clone();
        old_marker["metadata"]["annotations"][keys::IMPORT_NAME] = json!("kube-dns");
        let mut import = RevisionImport::of_marker(&old_marker, Vec::new());
        if !recorded {
            import.manifest = None;
        }
        let mut live = live_of(vec![web]);
        live.imports = vec![import];
        live.set_aside_left_earlier(&new, Some(&deployed));
        let old = live.old_graph(&new, Some(&deployed));
        diff_graphs(&old, &new, &OldSide::Live(Box::new(live)), Detail::Fields)
    }

    /// Without the deployed build, a marker whose content changed shows as
    /// changed, with the old content its revision recorded.
    #[test]
    fn a_live_diff_shows_a_changed_import_from_its_recorded_manifest() {
        let result = diff_with_changed_import(true);
        let json = result.doc.to_json();
        assert!(result.has_diff(), "{json}");
        assert!(json.contains("kube-dns"), "{json}");
        assert!(!json.contains(kix::plan::OLD_NOT_RECORDED), "{json}");
        let text = text_output(&result);
        assert!(text.contains("platform-dns"), "{text}");
        assert!(!text.contains("added"), "{text}");
    }

    /// Without the deployed build, a marker whose content changed and whose
    /// revision recorded no manifest shows as changed with the old content
    /// not recorded, and never as added.
    #[test]
    fn a_live_diff_shows_a_changed_import_without_a_recorded_manifest_as_not_recorded() {
        let result = diff_with_changed_import(false);
        let json = result.doc.to_json();
        assert!(result.has_diff(), "{json}");
        assert!(json.contains(kix::plan::OLD_NOT_RECORDED), "{json}");
        let text = text_output(&result);
        assert!(text.contains(kix::plan::OLD_NOT_RECORDED), "{text}");
        assert!(!text.contains("added"), "{text}");
    }

    /// The object an older Kix applied for a marker holds content from
    /// before the deployed build, which changed the marker. `kix plan
    /// --read-only` of the deployed build finds no change, and still lists
    /// the object among the unused import markers.
    #[test]
    fn a_live_diff_does_not_read_an_import_from_the_object_an_older_kix_applied() {
        let (new, web, marker, deployed) = build_with_import();
        let mut leftover = marker.clone();
        leftover["metadata"]["annotations"] =
            json!({ keys::MODE: "import", keys::IMPORT_NAME: "an-older-name" });
        let mut live = live_of(vec![web, leftover]);
        live.imports = vec![RevisionImport::of_marker(&marker, Vec::new())];
        live.set_aside_left_earlier(&new, Some(&deployed));
        let old = live.old_graph(&new, Some(&deployed));
        let result = diff_graphs(&old, &new, &OldSide::Live(Box::new(live)), Detail::Fields);
        assert!(!result.has_diff(), "{}", result.doc.to_json());
        let [entry] = result.doc.prune.items() else {
            panic!("{}", result.doc.to_json());
        };
        assert!(entry.import_marker);
    }

    /// A marker an older Kix applied is on the cluster, and the build does
    /// not make it. `kix plan --read-only` counts it among the import
    /// markers that left the build, as a deploy finds.
    #[test]
    fn a_live_diff_lists_a_marker_an_older_kix_applied_as_left_the_build() {
        let (new, web, marker, mut deployed) = build_with_import();
        deployed.imports.clear();
        let mut live = live_of(vec![web, marker]);
        live.set_aside_left_earlier(&new, Some(&deployed));
        let names: Vec<&str> = live.orphans.iter().map(|r| r.name.as_str()).collect();
        assert_eq!(names, ["platform-dns"]);

        let old = live.old_graph(&new, Some(&deployed));
        let result = diff_graphs(&old, &new, &OldSide::Live(Box::new(live)), Detail::Plain);
        let pruned: Vec<_> = result
            .doc
            .prune
            .items()
            .iter()
            .map(|p| p.resource.clone())
            .collect();
        assert_eq!(pruned.len(), 1, "{pruned:?}");
        assert!(result.doc.prune.items()[0].import_marker);
        let text = text_output(&result);
        assert!(
            text.contains("1 unused import marker(s) from an earlier version of Kix, still on"),
            "{text}"
        );
    }
}
