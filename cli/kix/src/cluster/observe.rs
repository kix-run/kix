//! Read what each Kix cluster's current deploy left on a Kubernetes cluster.
//!
//! [`observe`] reads the deploy records and lists Kix's objects once, then
//! gives three facts for every object the current deploy should have:
//!
//! - presence: is the object on the cluster ([`Presence`]),
//! - content: does it still hold what Kix applied ([`DriftVerdict`]),
//! - readiness: is it ready by the rules a deploy waits on ([`Readiness`]).
//!
//! The objects a deploy should have come from its record's revisions, or
//! from its package index when its Kix cluster is not read from revisions
//! ([`super::tenancy::Tenancy::index_of`]). Every machine can read both. A
//! record with neither falls back to following `kix.run/depends-on` from the
//! record's own object. The revisions and the index also name each object.
//! For a record without names, Kix names a missing object from the local Nix
//! store when the build is there.

use std::borrow::Borrow;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

use kube::api::DynamicObject;
use kube::client::Client;

use super::activation::{OpenedRecords, Record};
use super::drift::{self, DriftVerdict};
use super::edges::Edges;
use super::errors::FetchError;
use super::field_manager::FieldManager;
use super::inventory;
use super::readiness;
use super::revision::{AppliedHashes, Need, Slot};
use super::tenancy::Problem;
use crate::eval::package_index::{IndexedName, ObjectName, RecordPackageIndex};
use crate::eval::store_graph::{self, StoreEntry};
use crate::manifest::keys;
use crate::manifest::lifecycle::{self, Lifecycle, lifecycle_of_live};
use crate::manifest::types::{CLUSTER_SCOPED, ResourceId};

/// Which Kix clusters [`observe`] reads.
#[derive(Debug, Clone, Copy)]
pub enum ObserveScope<'a> {
    /// One Kix cluster, by the name its records carry.
    Cluster(&'a str),
    /// Every Kix cluster that has a current deploy record.
    All,
}

/// What [`observe`] read.
#[derive(Debug, Clone)]
pub struct Observation {
    /// One view for each Kix cluster in scope that has a current record,
    /// sorted by cluster name.
    pub clusters: Vec<ClusterView>,
    /// Resource types this account may not list, such as `secrets`. Objects
    /// of these kinds are [`Presence::Unknown`] when Kix cannot see them.
    pub unreadable: Vec<String>,
    /// Group versions whose API did not answer discovery. Objects of kinds
    /// they may serve are [`Presence::Unknown`].
    pub unavailable: Vec<super::discovery::Unavailable>,
    /// What Kix could not read about which objects the Kix clusters in scope
    /// deploy, such as a revision a record names that is missing. The views
    /// hold what Kix could read.
    pub problems: Vec<Problem>,
    /// Objects that carry Kix's `managed-by` label but that no Kix field
    /// manager wrote, so no deploy record holds them. Controllers and
    /// operators copy Kix's labels onto the objects they make. Sorted by id,
    /// whatever the scope.
    pub copies: Vec<CopiedObject>,
}

/// An object that carries Kix's labels and that Kix did not write
/// ([`Observation::copies`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CopiedObject {
    pub rid: ResourceId,
    pub uid: Option<String>,
}

/// An object an earlier deploy left on the cluster when it did not prune,
/// which the current record lists as a kept orphan.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KeptObject {
    pub rid: ResourceId,
    /// The package instance that held the object before it left the build,
    /// keyed `namespace/instance`, when the record says.
    pub instance: Option<String>,
    /// [`Presence::Present`], [`Presence::Missing`], or [`Presence::Unknown`].
    pub presence: Presence,
    pub uid: Option<String>,
    pub resource_version: Option<String>,
}

/// One Kix cluster's current deploy and its objects.
#[derive(Debug, Clone)]
pub struct ClusterView {
    pub cluster: String,
    /// The current (`Active` or `Degraded`) deploy record.
    pub record: Record,
    /// Where the list of expected objects came from.
    pub expected_from: ExpectedFrom,
    /// Every object the current deploy should have, once, in the order of the
    /// record's index.
    pub objects: Vec<ObjectView>,
    /// Objects of this Kix cluster that are not in the current deploy and are
    /// being deleted, sorted by id. A prune deleted them, or someone did, and
    /// a finalizer or a slow shutdown still holds them.
    pub leaving: Vec<Leaving>,
    /// The newest deploy that failed after the current one was deployed. A
    /// failed deploy leaves the current record in place, so its objects are
    /// checked here apart from the current deploy's.
    pub failed: Option<FailedDeploy>,
    /// Every deploy of this Kix cluster that stopped without becoming
    /// current, oldest first: the records the next deploy takes in.
    pub stopped: Vec<StoppedDeploy>,
    /// The objects the current record lists as kept orphans, in its order.
    /// Empty for a record an older Kix wrote, which lists whole builds.
    pub kept: Vec<KeptObject>,
}

/// A deploy that stopped without becoming current, `Failed` or `Partial`.
#[derive(Debug, Clone)]
pub struct StoppedDeploy {
    pub record: Record,
    /// How many objects on the cluster hold what this deploy applied and
    /// not what the current deploy applied, or `None` when the record has
    /// no revisions to tell. While this is above zero, the cluster runs
    /// objects from two builds.
    pub written: Option<usize>,
}

/// A deploy that failed after the current deploy.
#[derive(Debug, Clone)]
pub struct FailedDeploy {
    pub record: Record,
    /// The objects of the failed build whose kind, namespace, and name are
    /// not among the current deploy's objects, checked like those. An object
    /// both builds have is checked once, as part of the current deploy,
    /// against what the cluster holds now.
    pub objects: Vec<ObjectView>,
}

/// An object of a Kix cluster that left its build and is still being
/// deleted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Leaving {
    pub rid: ResourceId,
    /// The package the object belonged to, keyed `namespace/instance`, or
    /// `None` for a cluster-level object.
    pub package: Option<String>,
    pub deleting: Deleting,
}

/// An object's deletion that has not finished.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Deleting {
    /// The object's `metadata.deletionTimestamp` (RFC 3339).
    pub since: String,
    /// The finalizers that still hold it.
    pub finalizers: Vec<String>,
}

impl Deleting {
    /// Return the deletion of `obj`, or `None` when it is not being deleted.
    pub fn of(obj: &DynamicObject) -> Option<Deleting> {
        let since = obj.metadata.deletion_timestamp.as_ref()?;
        Some(Deleting {
            since: serde_json::to_value(since)
                .ok()
                .and_then(|t| t.as_str().map(str::to_string))
                .unwrap_or_default(),
            finalizers: readiness::finalizers_of(obj),
        })
    }
}

/// Where [`ClusterView::objects`] came from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ExpectedFrom {
    /// The record's revisions, or its package index when its Kix cluster is
    /// not read from revisions.
    Index,
    /// The `kix.run/depends-on` annotations of live objects, starting at the
    /// record's own object. Used for a record without an index.
    DependsOn,
    /// Neither. The record has no index and its object is not on the
    /// cluster, so Kix cannot tell which objects the deploy made.
    Nothing,
}

/// One object of a deploy.
#[derive(Debug, Clone)]
pub struct ObjectView {
    /// The hash the deploy's revision gives the object
    /// ([`super::revision::RevisionObject::hash`]), or its
    /// `kix.run/identity-hash` in the build of a record an older Kix wrote.
    pub hash: String,
    /// The object's kind, namespace, and name. When Kix cannot name a missing
    /// object, the kind is `Unknown` and `named` is false.
    pub rid: ResourceId,
    pub named: bool,
    /// The package the object belongs to, keyed `namespace/instance`, or
    /// `None` for a cluster-level object.
    pub package: Option<String>,
    pub presence: Presence,
    /// The drift check of the live object. `None` when it is not on the
    /// cluster.
    pub content: Option<DriftVerdict>,
    pub readiness: Readiness,
    /// The object's deletion when it is being deleted. Its readiness is then
    /// [`Readiness::NotReady`].
    pub deleting: Option<Deleting>,
    /// Identity hashes of the deploy's objects that this object depends on,
    /// from its live `kix.run/depends-on`.
    pub depends_on: Vec<String>,
    /// What the object depends on, with the relation, such as `controller`.
    /// It comes from the record's revisions, or from the live
    /// `kix.run/depends-on` of an object a record of an older Kix holds,
    /// which names no relation. It can name objects outside the deploy.
    pub needs: Vec<Need>,
    /// The live object's `metadata.uid`, when it is on the cluster.
    pub uid: Option<String>,
    /// The live object's `metadata.resourceVersion`, when it is on the
    /// cluster.
    pub resource_version: Option<String>,
    /// The applied hash Kix judges the object's content by: a hash of the
    /// fields Kix applied, as a deploy record holds it. `None` when no
    /// record holds one.
    pub applied_hash: Option<String>,
    /// The names of the deploy records whose revisions name the object, of
    /// any Kix cluster, sorted. It always holds the view's record.
    pub records: Vec<String>,
    /// The lifecycle the object's package gives it, such as `stateful`, from
    /// its instance revision or its live `kix.run/lifecycle` note.
    pub lifecycle: Option<String>,
    /// Why Kix could not check the object, when its presence is
    /// [`Presence::Unknown`] or [`Presence::Ambiguous`].
    pub unread: Option<String>,
}

/// Whether an object is on the cluster.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Presence {
    Present,
    /// An import marker that an older Kix applied, which is on the cluster.
    /// The marker is a `PackageInstance` that stands for an object Kix does
    /// not manage. An import marker a revision lists is not checked at all.
    External,
    /// Kix can read the object's kind, and the cluster has no object with its
    /// identity hash or its name.
    Missing,
    /// The object is not on the cluster under its identity hash, and Kix
    /// cannot look it up by name. Its record was written before records
    /// stored each object's API group, and more than one group the cluster
    /// serves has a kind of that name.
    Ambiguous,
    /// The account may not list the object's kind, so Kix cannot tell.
    Unknown,
}

/// Whether an object is ready.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Readiness {
    Ready,
    /// Not ready, with the reason in a few words, such as `0/1 ready`.
    NotReady(String),
    /// The kind has no readiness, as a ConfigMap, or the object is not on the
    /// cluster.
    NotApplicable,
}

impl ClusterView {
    /// Return the objects that depend directly on the object with identity
    /// hash `hash`.
    pub fn needed_by(&self, hash: &str) -> Vec<&ObjectView> {
        self.objects
            .iter()
            .filter(|o| o.depends_on.iter().any(|d| d == hash))
            .collect()
    }
}

/// Return the identity hashes of the objects on the cluster that depend,
/// directly or through other objects, on a [`Presence::Missing`] object.
pub fn at_risk(view: &ClusterView) -> BTreeSet<String> {
    let mut broken: HashSet<&str> = view
        .objects
        .iter()
        .filter(|o| o.presence == Presence::Missing)
        .map(|o| o.hash.as_str())
        .collect();
    let mut out = BTreeSet::new();
    loop {
        let found: Vec<&str> = view
            .objects
            .iter()
            .filter(|o| o.presence != Presence::Missing && !broken.contains(o.hash.as_str()))
            .filter(|o| o.depends_on.iter().any(|d| broken.contains(d.as_str())))
            .map(|o| o.hash.as_str())
            .collect();
        if found.is_empty() {
            return out;
        }
        for hash in found {
            broken.insert(hash);
            out.insert(hash.to_string());
        }
    }
}

/// Read the current deploy records in `scope` and list Kix's objects once,
/// and return what each deploy should have and what the cluster holds.
///
/// The records are read before the objects. A deploy applies its objects
/// before its record becomes current, so every object a record read here
/// lists is on the cluster when the objects are listed, unless it is gone.
pub async fn observe(
    client: &Client,
    discovery: &super::discovery::Discovery,
    records: &OpenedRecords,
    scope: ObserveScope<'_>,
) -> Result<Observation, FetchError> {
    let mut current = match records.records() {
        Some(records) => records
            .all_current_deploys()
            .await
            .map_err(FetchError::RecordsError)?,
        None => BTreeMap::new(),
    };
    if let ObserveScope::Cluster(cluster) = scope {
        current.retain(|name, _| name == cluster);
    }
    let sweep =
        inventory::sweep_managed(client, discovery, records, inventory::SweepScope::All).await?;
    let tenancy = &sweep.tenancy;
    let mut copies: Vec<CopiedObject> = sweep
        .copies
        .iter()
        .map(|o| CopiedObject {
            rid: drift::resource_id(o),
            uid: o.metadata.uid.clone(),
        })
        .collect();
    copies.sort_by(|a, b| a.rid.cmp(&b.rid));
    let problems = tenancy
        .problems()
        .iter()
        .filter(|p| p.cluster().is_none_or(|c| current.contains_key(c)))
        .cloned()
        .collect();
    let apis = Apis::of(discovery, &sweep.forbidden);
    let live = Live::of(&sweep.managed).or_named(&sweep.copies);
    let mut clusters: Vec<ClusterView> = Vec::with_capacity(current.len());
    for (cluster, deploy) in current {
        let applied = AppliedHashes::of(
            std::iter::once(&deploy.current).chain(&deploy.stopped),
            tenancy.revisions(),
        );
        let lookup = |hashes: &[&str]| store_graph::lookup_hashes(hashes.iter().copied());
        let index = tenancy.index_of(&deploy.current);
        let manager = tenancy.manager_of(&cluster);
        let edges = edges_of(tenancy, &deploy.current);
        let mut view = view(
            cluster.clone(),
            deploy.current,
            index,
            &live,
            &edges,
            &apis,
            &applied,
            &manager,
            lookup,
        );
        let instances = super::migrate::Instances::of_revisions(
            tenancy.revisions().filter(|r| r.spec.cluster == cluster),
        );
        view.leaving = leaving(&view, &sweep.managed, &instances, |obj| {
            tenancy.owners_of(obj)
        });
        view.kept = kept(&view.record, tenancy, &live, &apis);
        held_by(&mut view.objects, &view.record, tenancy, &live);
        view.stopped = stopped(
            &view.record,
            deploy.stopped,
            &applied,
            |name| tenancy.revision(name),
            &live,
            &manager,
        );
        view.failed = deploy.failed_since.map(|record| {
            let index = tenancy.index_of(&record);
            let edges = edges_of(tenancy, &record);
            let mut failed = self::view(
                cluster, record, index, &live, &edges, &apis, &applied, &manager, lookup,
            );
            held_by(&mut failed.objects, &failed.record, tenancy, &live);
            failed_only(&view, failed)
        });
        clusters.push(view);
    }
    let recorded: HashSet<&ResourceId> = clusters
        .iter()
        .flat_map(|view| view.objects.iter().map(|o| &o.rid))
        .collect();
    copies.retain(|copy| !recorded.contains(&copy.rid));
    for view in &mut clusters {
        describe_from_pods(client, &mut view.objects, &live).await;
        if let Some(failed) = &mut view.failed {
            describe_from_pods(client, &mut failed.objects, &live).await;
        }
    }
    Ok(Observation {
        clusters,
        unreadable: sweep.forbidden,
        unavailable: sweep.unavailable,
        problems,
        copies,
    })
}

/// The APIs the cluster serves, as [`view`] needs them.
#[derive(Debug, Default)]
struct Apis {
    /// `(group, kind)` of each API this account may not list.
    unreadable: HashSet<(String, String)>,
    /// The groups with a version whose API did not answer discovery. A kind
    /// of one of them that discovery lacks may be served behind it.
    unavailable: HashSet<String>,
    /// The API groups that serve each kind.
    groups_by_kind: HashMap<String, BTreeSet<String>>,
    /// Discovery lists only some of the kinds the cluster serves
    /// ([`super::discovery::Discovery::partial`]).
    partial: bool,
}

impl Apis {
    /// Return why Kix cannot tell whether an object of `rid`'s kind is on
    /// the cluster, or `None` when it can.
    fn unread(&self, rid: &ResourceId) -> Option<String> {
        let kind = crate::manifest::types::qualified_kind(&rid.group, &rid.kind);
        if self
            .unreadable
            .contains(&(rid.group.clone(), rid.kind.clone()))
        {
            Some(format!("this account may not list {kind} objects"))
        } else if self.serves(&rid.group, &rid.kind) {
            None
        } else if self.unavailable.contains(&rid.group) {
            Some(format!("the API of group {} did not answer", rid.group))
        } else if self.partial {
            Some(format!("the saved objects hold no {kind} objects"))
        } else {
            None
        }
    }

    /// Return why Kix cannot tell whether an object it cannot name is on the
    /// cluster, or `None` when it read every kind.
    fn unread_unnamed(&self) -> Option<String> {
        (!self.unreadable.is_empty() || !self.unavailable.is_empty() || self.partial)
            .then(|| "Kix cannot name the object, and some kinds were not read".to_string())
    }

    /// Return whether discovery found `kind` in `group`.
    fn serves(&self, group: &str, kind: &str) -> bool {
        self.groups_by_kind
            .get(kind)
            .is_some_and(|groups| groups.contains(group))
    }

    /// Index `discovery`, where `forbidden` names the resources (as
    /// [`inventory::resource_fqn`] writes them) this account may not list.
    fn of(discovery: &super::discovery::Discovery, forbidden: &[String]) -> Apis {
        let mut apis = Apis {
            partial: discovery.is_partial(),
            unavailable: discovery
                .unavailable()
                .iter()
                .map(|u| u.group.clone())
                .collect(),
            ..Apis::default()
        };
        for (ar, _) in discovery.iter() {
            apis.groups_by_kind
                .entry(ar.kind.clone())
                .or_default()
                .insert(ar.group.clone());
            if forbidden.contains(&inventory::resource_fqn(ar)) {
                apis.unreadable.insert((ar.group.clone(), ar.kind.clone()));
            }
        }
        apis
    }

    /// Return the id of an object that an index written before indexes
    /// stored groups names. Its group is the one group that serves its kind.
    /// Return `None` when several groups serve the kind. When none does, the
    /// object cannot be on the cluster, and the id takes the core group.
    fn resolve(&self, name: &ObjectName) -> Option<ResourceId> {
        let groups = self.groups_by_kind.get(&name.0);
        match groups.map_or(0, BTreeSet::len) {
            0 => Some(name.resource_id("")),
            1 => groups
                .and_then(|g| g.first())
                .map(|group| name.resource_id(group)),
            _ => None,
        }
    }
}

/// The objects a sweep found, indexed for [`view`]. An older Kix stamped
/// each object it applied with its build hash, and the package index of a
/// record it wrote names objects by that hash, so `by_hash` finds those.
/// Every other object is found by name.
struct Live<'a> {
    by_hash: HashMap<&'a str, &'a DynamicObject>,
    by_rid: HashMap<ResourceId, &'a DynamicObject>,
}

impl<'a> Live<'a> {
    fn of(objects: &'a [impl Borrow<DynamicObject>]) -> Live<'a> {
        let objects = || objects.iter().map(Borrow::borrow);
        Live {
            by_hash: objects()
                .filter_map(|o| Some((annotation(o, keys::IDENTITY_HASH)?, o)))
                .collect(),
            by_rid: objects().map(|o| (drift::resource_id(o), o)).collect(),
        }
    }

    /// Return this index with each of `copies` found by name, unless Kix
    /// wrote an object of that name. An object a deploy record names can be
    /// among them: a restore from a backup can create it again without the
    /// entry of Kix's field manager. It is on the cluster, so it is not
    /// missing, and the drift check says that Kix did not write it.
    fn or_named(mut self, copies: &'a [impl Borrow<DynamicObject>]) -> Live<'a> {
        for copy in copies.iter().map(Borrow::borrow) {
            self.by_rid.entry(drift::resource_id(copy)).or_insert(copy);
        }
        self
    }
}

/// Return the dependency edges `record`'s revisions record, or none for a
/// record without a readable map. [`view`] reads the edges of an object they
/// do not record from its live object.
fn edges_of(tenancy: &super::tenancy::Tenancy, record: &Record) -> Edges {
    match &record.revisions {
        Some(Ok(map)) => Edges::of_revisions(map.names().filter_map(|n| tenancy.revision(n))),
        _ => Edges::default(),
    }
}

/// One expected object before it is checked.
struct Expected {
    hash: String,
    package: Option<String>,
}

/// Build the view of one cluster's current deploy from the live objects.
///
/// `index` lists the record's objects ([`super::tenancy::Tenancy::index_of`]),
/// and `edges` what each of them depends on. An object whose edges `edges`
/// does not record is one of a record an older Kix wrote, or of a format 1
/// revision. Its edges come from the `kix.run/depends-on` note of its live
/// object. `lookup` names identity hashes from the local store (see
/// [`store_graph::lookup_hashes`]). It runs at most once, and only for a
/// record without names.
#[allow(clippy::too_many_arguments)]
fn view(
    cluster: String,
    record: Record,
    index: Option<RecordPackageIndex>,
    live: &Live<'_>,
    edges: &Edges,
    apis: &Apis,
    applied: &AppliedHashes,
    manager: &FieldManager,
    lookup: impl FnOnce(&[&str]) -> HashMap<String, StoreEntry>,
) -> ClusterView {
    let root = record.identity_hash.clone().unwrap_or_default();
    let (expected_from, mut expected) = match &index {
        Some(index) => {
            let mut out = Vec::new();
            for (key, package) in &index.packages {
                // An instance revision without its PackageInstance object
                // indexes the instance with an empty hash, which names no
                // object.
                let instance = std::iter::once(&package.instance).filter(|h| !h.is_empty());
                for hash in instance.chain(&package.resources) {
                    out.push(Expected {
                        hash: hash.clone(),
                        package: Some(key.clone()),
                    });
                }
            }
            out.extend(index.cluster_level.iter().map(|hash| Expected {
                hash: hash.clone(),
                package: None,
            }));
            (ExpectedFrom::Index, out)
        }
        None if live.by_hash.contains_key(root.as_str()) => (ExpectedFrom::DependsOn, Vec::new()),
        None => (ExpectedFrom::Nothing, Vec::new()),
    };

    // Without an index, follow `kix.run/depends-on` from the record. A
    // dependency with no live object may be a file such as a Secret's SOPS
    // source, which the annotation also lists. The local store tells files
    // from objects when it has the build.
    let mut store: Option<HashMap<String, StoreEntry>> = None;
    let mut lookup = Some(lookup);
    if expected_from == ExpectedFrom::DependsOn {
        let (found, unresolved) = walk_depends_on(&root, live);
        let wanted: Vec<&str> = unresolved.keys().map(String::as_str).collect();
        let entries = lookup.take().map(|f| f(&wanted)).unwrap_or_default();
        for obj in found {
            expected.push(Expected {
                hash: annotation(obj, keys::IDENTITY_HASH)
                    .unwrap_or_default()
                    .to_string(),
                package: package_of(obj),
            });
        }
        for (dep, sops_sources) in &unresolved {
            let not_object =
                matches!(entries.get(dep), Some(StoreEntry::Other)) || sops_sources.contains(dep);
            if !not_object {
                expected.push(Expected {
                    hash: dep.clone(),
                    package: None,
                });
            }
        }
        store = Some(entries);
    }

    // An import marker a revision lists is not an object the deploy made,
    // so status does not check it.
    let mut seen = HashSet::new();
    expected.retain(|e| {
        e.hash != root
            && !index.as_ref().is_some_and(|i| i.imports.contains(&e.hash))
            && seen.insert(e.hash.clone())
    });

    // Name each object: from the index, else from its live object, else from
    // the local store.
    let index_name = |hash: &str| index.as_ref()?.name_of(hash);
    let unnamed: Vec<&str> = expected
        .iter()
        .filter(|e| index_name(&e.hash).is_none() && !live.by_hash.contains_key(e.hash.as_str()))
        .map(|e| e.hash.as_str())
        .collect();
    let store = match (store, lookup) {
        (Some(store), _) => store,
        (None, Some(lookup)) if !unnamed.is_empty() => lookup(&unnamed),
        _ => HashMap::new(),
    };

    let expected_hashes: HashSet<&str> = expected.iter().map(|e| e.hash.as_str()).collect();
    let mut objects: Vec<ObjectView> = expected
        .iter()
        .map(|e| {
            let by_hash = live.by_hash.get(e.hash.as_str()).copied();
            // An index written before indexes stored groups names an object
            // without its group. The live object says it, and otherwise the
            // one group that serves the kind does.
            let mut ambiguous = None;
            let name = match index_name(&e.hash) {
                Some(IndexedName::Named(rid)) => Some(rid),
                Some(IndexedName::GroupUnknown(name)) => match (by_hash, apis.resolve(&name)) {
                    (Some(o), _) => Some(drift::resource_id(o)),
                    (None, Some(rid)) => Some(rid),
                    (None, None) => {
                        ambiguous = Some(name.resource_id(""));
                        None
                    }
                },
                None => by_hash
                    .map(drift::resource_id)
                    .or_else(|| match store.get(&e.hash) {
                        Some(StoreEntry::Resource(rid)) => Some(rid.clone()),
                        _ => None,
                    }),
            };
            // An older version of the object is live under another identity
            // hash, which a deploy that failed partway can leave. It is not
            // missing.
            let obj =
                by_hash.or_else(|| name.as_ref().and_then(|rid| live.by_rid.get(rid)).copied());
            let unread = match &name {
                Some(rid) => apis.unread(rid),
                None => apis.unread_unnamed(),
            };
            let deleting = obj.and_then(Deleting::of);
            let (presence, content, readiness, depends_on) = match obj {
                Some(obj) => {
                    let marker = lifecycle_of_live(obj) == Lifecycle::Marker;
                    let recorded = name.as_ref().is_some_and(|rid| edges.records(rid));
                    let noted = match recorded {
                        true => Vec::new(),
                        false => noted_depends_on(obj)
                            .filter(|d| expected_hashes.contains(d))
                            .map(str::to_string)
                            .collect(),
                    };
                    (
                        if marker {
                            Presence::External
                        } else {
                            Presence::Present
                        },
                        Some(
                            drift::check_object(
                                obj,
                                applied.for_live(obj, manager, Some(record.name.as_str())),
                                manager,
                            )
                            .verdict,
                        ),
                        if marker {
                            Readiness::NotApplicable
                        } else {
                            readiness_of(obj)
                        },
                        noted,
                    )
                }
                None if ambiguous.is_some() => {
                    (Presence::Ambiguous, None, Readiness::NotApplicable, vec![])
                }
                None if unread.is_some() => {
                    (Presence::Unknown, None, Readiness::NotApplicable, vec![])
                }
                None => (Presence::Missing, None, Readiness::NotApplicable, vec![]),
            };
            let unread = match (&presence, &ambiguous) {
                (Presence::Ambiguous, Some(rid)) => Some(format!(
                    "the deploy record does not say the API group of {}, and several groups serve that kind",
                    rid.kind
                )),
                (Presence::Unknown, _) => unread,
                _ => None,
            };
            let applied_hash = match (obj, &name) {
                (Some(obj), _) => applied
                    .for_live(obj, manager, Some(record.name.as_str()))
                    .map(str::to_string),
                (None, Some(rid)) => applied.entry(rid, &e.hash).map(str::to_string),
                (None, None) => None,
            };
            let name = name.or(ambiguous);
            ObjectView {
                needs: Vec::new(),
                uid: obj.and_then(|o| o.metadata.uid.clone()),
                resource_version: obj.and_then(|o| o.metadata.resource_version.clone()),
                applied_hash,
                records: Vec::new(),
                lifecycle: None,
                unread,
                named: name.is_some(),
                rid: name.unwrap_or_else(|| unnamed_rid(&e.hash)),
                hash: e.hash.clone(),
                package: e.package.clone(),
                presence,
                content,
                readiness,
                deleting,
                depends_on,
            }
        })
        .collect();

    // A record of an earlier release can name the definitions Kix installs
    // itself, and the local store names them for a record whose index has no
    // names. No record owns them now, and the sweep leaves them out.
    let own_crds: HashSet<String> = objects
        .iter()
        .filter(|o| o.named && lifecycle::is_kix_crd_named(o.rid.group_kind(), Some(&o.rid.name)))
        .map(|o| o.hash.clone())
        .collect();
    objects.retain(|o| !own_crds.contains(&o.hash));
    for object in &mut objects {
        object.depends_on.retain(|d| !own_crds.contains(d));
    }

    // An object on the cluster depends on each object of the deploy that
    // `edges` names for it.
    let hash_by_rid: HashMap<ResourceId, String> = objects
        .iter()
        .filter(|o| o.named)
        .map(|o| (o.rid.clone(), o.hash.clone()))
        .collect();
    let rid_by_hash: HashMap<&str, &ResourceId> = objects
        .iter()
        .filter(|o| o.named)
        .map(|o| (o.hash.as_str(), &o.rid))
        .collect();
    let mut needs: Vec<Vec<Need>> = Vec::with_capacity(objects.len());
    for object in &objects {
        needs.push(if object.named && edges.records(&object.rid) {
            edges.needs(&object.rid).cloned().collect()
        } else {
            object
                .depends_on
                .iter()
                .filter_map(|d| rid_by_hash.get(d.as_str()))
                .map(|rid| Need::of(rid, None))
                .collect()
        });
    }
    for (object, needs) in objects.iter_mut().zip(needs) {
        object.needs = needs;
        let on_cluster = matches!(object.presence, Presence::Present | Presence::External);
        if on_cluster && object.named && edges.records(&object.rid) {
            object.depends_on = edges
                .needs(&object.rid)
                .filter_map(|n| hash_by_rid.get(&n.resource_id()).cloned())
                .collect();
            object.depends_on.dedup();
        }
    }

    ClusterView {
        cluster,
        record,
        expected_from,
        objects,
        leaving: Vec::new(),
        failed: None,
        stopped: Vec::new(),
        kept: Vec::new(),
    }
}

/// Return the live object that `object` joins, by identity hash, then by
/// name.
fn live_of<'a>(object: &ObjectView, live: &Live<'a>) -> Option<&'a DynamicObject> {
    live.by_hash
        .get(object.hash.as_str())
        .or_else(|| live.by_rid.get(&object.rid))
        .copied()
}

/// Name the deploy records that hold each of `objects`, of `record`'s
/// view, and the lifecycle each one's package gives it.
fn held_by(
    objects: &mut [ObjectView],
    record: &Record,
    tenancy: &super::tenancy::Tenancy,
    live: &Live<'_>,
) {
    let slots: HashMap<&str, Option<&str>> = match &record.revisions {
        Some(Ok(map)) => map
            .instances
            .iter()
            .filter_map(|(key, name)| match &tenancy.revision(name)?.spec.slot {
                Slot::Instance { lifecycle, .. } => Some((key.as_str(), lifecycle.as_deref())),
                Slot::ClusterLevel | Slot::KeptOrphans => None,
            })
            .collect(),
        _ => HashMap::new(),
    };
    for object in objects {
        let mut records = if object.named {
            tenancy.records_holding(&object.rid)
        } else {
            Vec::new()
        };
        if !records.contains(&record.name) {
            records.push(record.name.clone());
            records.sort();
        }
        object.records = records;
        let from_slot = object
            .package
            .as_deref()
            .and_then(|key| slots.get(key).copied().flatten());
        object.lifecycle = from_slot.map(str::to_string).or_else(|| {
            live_of(object, live)
                .and_then(|o| annotation(o, keys::LIFECYCLE))
                .map(str::to_string)
        });
    }
}

/// Return the objects `record` lists as kept orphans, each joined with its
/// live object.
fn kept(
    record: &Record,
    tenancy: &super::tenancy::Tenancy,
    live: &Live<'_>,
    apis: &Apis,
) -> Vec<KeptObject> {
    let super::tenancy::Kept::Objects(objects) = tenancy.kept(record) else {
        return Vec::new();
    };
    objects
        .into_iter()
        .map(|o| {
            let rid = o.resource_id();
            let obj = live.by_rid.get(&rid).copied();
            let presence = match obj {
                Some(_) => Presence::Present,
                None if apis.unread(&rid).is_some() => Presence::Unknown,
                None => Presence::Missing,
            };
            KeptObject {
                instance: o
                    .instance
                    .as_ref()
                    .map(|i| format!("{}/{}", i.namespace, i.name)),
                presence,
                uid: obj.and_then(|o| o.metadata.uid.clone()),
                resource_version: obj.and_then(|o| o.metadata.resource_version.clone()),
                rid,
            }
        })
        .collect()
}

/// Count, for each record of `records`, the live objects whose applied hash
/// is one that record's revisions hold and the revisions of `current` do
/// not. `applied` consulted `current` and every record of `records`. An
/// object two stopped records both wrote counts for the older one
/// ([`AppliedHashes::written_by`]), as the plan labels it.
///
/// The count is `None` when the record's revisions cannot say what it
/// applied: it has no readable map, a revision its map names was not read,
/// or a revision with objects holds no applied hashes, as when the deploy
/// stopped before it wrote them.
fn stopped<'a>(
    current: &Record,
    records: Vec<Record>,
    applied: &AppliedHashes,
    revision: impl Fn(&str) -> Option<&'a super::revision::Revision>,
    live: &Live<'_>,
    manager: &FieldManager,
) -> Vec<StoppedDeploy> {
    let known = |record: &Record| match &record.revisions {
        Some(Ok(map)) => map.names().all(|name| {
            revision(name).is_some_and(|r| r.spec.objects.is_empty() || !r.applied.is_empty())
        }),
        _ => false,
    };
    let written: Vec<Option<usize>> = {
        let among: Vec<&Record> = records.iter().collect();
        records
            .iter()
            .map(|record| {
                known(record).then(|| {
                    applied
                        .applied_of(&record.name)
                        .filter(|(rid, hash)| {
                            live.by_rid.get(*rid).is_some_and(|obj| {
                                crate::cluster::fieldsv1::applied_content_hash(obj, manager)
                                    .as_deref()
                                    == Some(*hash)
                            }) && applied.written_by(rid, hash, &[current]).is_none()
                                && applied.written_by(rid, hash, &among)
                                    == Some(record.name.as_str())
                        })
                        .map(|(rid, _)| rid)
                        .collect::<HashSet<_>>()
                        .len()
                })
            })
            .collect()
    };
    records
        .into_iter()
        .zip(written)
        .map(|(record, written)| StoppedDeploy { record, written })
        .collect()
}

/// Return the objects of `live` that belong to `view`'s Kix cluster, are not
/// among the objects of its current deploy, and are being deleted. `owners`
/// names the Kix clusters an object belongs to. An object's package comes
/// from the revisions of that Kix cluster (`instances`), or from its live
/// note when an older Kix wrote it.
fn leaving(
    view: &ClusterView,
    live: &[impl Borrow<DynamicObject>],
    instances: &super::migrate::Instances,
    owners: impl Fn(&DynamicObject) -> Vec<String>,
) -> Vec<Leaving> {
    let rids: HashSet<&ResourceId> = view.objects.iter().map(|o| &o.rid).collect();
    let mut out: Vec<Leaving> = live
        .iter()
        .map(Borrow::borrow)
        .filter(|obj| !rids.contains(&drift::resource_id(obj)))
        .filter_map(|obj| Some((obj, Deleting::of(obj)?)))
        .filter(|(obj, _)| owners(obj).contains(&view.cluster))
        .map(|(obj, deleting)| {
            let rid = drift::resource_id(obj);
            Leaving {
                package: instances
                    .instance(&rid)
                    .map(str::to_string)
                    .or_else(|| package_of(obj)),
                rid,
                deleting,
            }
        })
        .collect();
    out.sort_by(|a, b| a.rid.cmp(&b.rid));
    out
}

/// Follow `kix.run/depends-on` from the live object with identity hash
/// `root`, for a record an older Kix wrote without a package index. Return
/// the live objects reached, and each dependency hash with no
/// live object together with the SOPS source hashes of the objects that
/// named it.
fn walk_depends_on<'a>(
    root: &str,
    live: &Live<'a>,
) -> (Vec<&'a DynamicObject>, BTreeMap<String, HashSet<String>>) {
    let mut found = Vec::new();
    let mut unresolved: BTreeMap<String, HashSet<String>> = BTreeMap::new();
    let mut visited: HashSet<&str> = HashSet::from([root]);
    let mut queue = vec![root.to_string()];
    while let Some(hash) = queue.pop() {
        let Some(obj) = live.by_hash.get(hash.as_str()).copied() else {
            continue;
        };
        if hash != root {
            found.push(obj);
        }
        let sops = annotation(obj, keys::SOPS_SOURCE)
            .map(|p| store_graph::store_hash(std::path::Path::new(p)))
            .filter(|h| !h.is_empty());
        for dep in noted_depends_on(obj) {
            match live.by_hash.get_key_value(dep) {
                Some((&key, _)) => {
                    if visited.insert(key) {
                        queue.push(key.to_string());
                    }
                }
                None => {
                    let entry = unresolved.entry(dep.to_string()).or_default();
                    entry.extend(sops.clone());
                }
            }
        }
    }
    (found, unresolved)
}

/// Return the failed deploy whose view is `failed`, keeping only its objects
/// that `current` does not name.
fn failed_only(current: &ClusterView, failed: ClusterView) -> FailedDeploy {
    let names: HashSet<&ResourceId> = current.objects.iter().map(|o| &o.rid).collect();
    let objects = failed
        .objects
        .into_iter()
        .filter(|o| o.named && !names.contains(&o.rid))
        .collect();
    FailedDeploy {
        record: failed.record,
        objects,
    }
}

/// Describe each object that is not ready as a deploy's wait describes it.
/// A Deployment, StatefulSet, or DaemonSet is described from its pods
/// ([`readiness::live_not_ready_reason`]), which costs one or two list
/// requests per such workload. Ready objects and other kinds cost none.
async fn describe_from_pods(client: &Client, objects: &mut [ObjectView], live: &Live<'_>) {
    let reads = objects.iter_mut().filter_map(|o| {
        if !matches!(o.readiness, Readiness::NotReady(_)) || o.deleting.is_some() {
            return None;
        }
        let obj = live_of(o, live)?;
        if !readiness::is_rollout(o.rid.group_kind()) {
            return None;
        }
        let rid = o.rid.clone();
        Some(async move {
            let reason = readiness::live_not_ready_reason(client, obj, rid.group_kind()).await;
            o.readiness = Readiness::NotReady(reason);
        })
    });
    futures::future::join_all(reads).await;
}

/// Return the readiness of a live object by the rules a deploy waits on. An
/// object being deleted is not ready, even of a kind that has no readiness.
fn readiness_of(obj: &DynamicObject) -> Readiness {
    let rid = drift::resource_id(obj);
    let kind = rid.group_kind();
    if let Some(reason) = readiness::deletion_reason(obj) {
        Readiness::NotReady(reason)
    } else if readiness::is_immediate(kind, &obj.data, readiness::has_declared_readiness(obj)) {
        Readiness::NotApplicable
    } else if readiness::check_readiness(obj, kind) {
        Readiness::Ready
    } else {
        Readiness::NotReady(readiness::not_ready_reason(obj, kind))
    }
}

/// Return the identity hashes the `kix.run/depends-on` note of `obj` lists,
/// for an object whose record recorded its edges nowhere else.
fn noted_depends_on(obj: &DynamicObject) -> impl Iterator<Item = &str> {
    keys::depends_on_hashes(annotation(obj, keys::DEPENDS_ON).unwrap_or(""))
}

fn package_of(obj: &DynamicObject) -> Option<String> {
    keys::package_of_meta(obj.metadata.annotations.as_ref()?)
}

fn annotation<'a>(obj: &'a DynamicObject, key: &str) -> Option<&'a str> {
    keys::get_meta(obj.metadata.annotations.as_ref()?, key)
}

/// Return the placeholder for an object Kix cannot name, which shows the
/// start of its identity hash.
fn unnamed_rid(hash: &str) -> ResourceId {
    ResourceId {
        group: String::new(),
        kind: "Unknown".to_string(),
        namespace: CLUSTER_SCOPED.to_string(),
        name: format!("(hash: {}...)", &hash[..12.min(hash.len())]),
    }
}

#[cfg(test)]
#[path = "observe_tests.rs"]
mod tests;
