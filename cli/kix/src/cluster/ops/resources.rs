//! [`ResourceIo`] against a real cluster.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use kube::{
    api::{Api, DeleteParams, DynamicObject},
    client::Client,
    discovery::{ApiResource, Scope},
};
use serde_json::Value;
use tokio::sync::RwLock;

use crate::legacy_domain::LegacyDomainError;
use crate::manifest::fixed::{FixedFields, Owned};
use crate::manifest::types::ResourceId;
use crate::plan::document::RemovedField;

use super::super::activation::{OpenedRecords, Records};
use super::super::apply::{self, ApplyError, ApplyResult};
use super::super::cancel::CancelToken;
use super::super::discovery::{self, KindLookup};
use super::super::errors::FetchError;
use super::super::field_manager::FieldManager;
use super::super::handover;
use super::super::migration_write::{self, WriteError};
use super::super::prune_guard::{PruneGuard, Pruned};
use super::super::readiness::{
    self, Changes, Deletion, ImportTarget, ReadinessError, ReadinessResult,
};
use super::super::revision::{AppliedKey, RevisionObject};
use super::{
    DeleteError, Migrations, NotDiscovered, OnStatus, ReadError, ReplaceError, ResourceIo,
};

/// Shared discovery cache of every kind the cluster serves, refreshed after
/// CRDs land. Refreshes merge into the existing cache (see
/// `discovery::merge_discovery`). Because the aggregated discovery document
/// churns after CRD writes and can transiently omit unrelated groups, a refresh
/// never forgets a kind already seen or replaces a cached kind when a group
/// version fails to respond.
type DiscoveryCache = Arc<RwLock<Vec<(ApiResource, Scope)>>>;

/// How long apply waits for an object a manifest expects something else to
/// have created (`kix.run/expects`). The creator is ready by the time this
/// runs, so the wait covers work done after becoming ready (such as a Job's
/// last step or an operator's first reconcile). Matches the default per-node
/// readiness timeout.
const EXPECTS_TIMEOUT: Duration = Duration::from_secs(180);

/// Return the propagation policy of the delete that starts a replace.
/// `Foreground` keeps the object until everything it owns is gone, so the
/// wait for the object covers its pods too. `Orphan` leaves what it owns on
/// the cluster. A kind that owns neither pods nor claims may still own
/// objects its controller makes, such as a Service's EndpointSlices, and
/// those go with it.
fn replace_propagation(owned: Owned) -> kube::api::PropagationPolicy {
    match owned {
        Owned::None | Owned::Deleted => kube::api::PropagationPolicy::Foreground,
        Owned::Kept => kube::api::PropagationPolicy::Orphan,
    }
}

/// How a [`KubeResources`] sends its writes. Fixed when it is made.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Writes {
    Persist,
    /// Send every SSA and DELETE with `dryRun=All`. Only [`super::DryRun`]
    /// constructs this mode, so dry-run writes never persist.
    DryRun,
}

/// Which applies take ownership of fields another field manager owns.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) enum Force {
    /// None: an apply that would change another manager's field is refused
    /// with a conflict.
    #[default]
    None,
    /// Every apply (`--force-conflicts`).
    All,
    /// The applies of these objects, the ones the plan labels as reverting
    /// drift, each while the API server's answer of what its forced apply
    /// takes is the plan's ([`apply::takes_back`]).
    Only(HashMap<ResourceId, Vec<crate::cluster::drift::TakenField>>),
}

impl Force {
    /// Return whether and when the apply of `rid` takes ownership.
    pub(crate) fn of(&self, rid: &ResourceId) -> apply::Takeover {
        match self {
            Force::None => apply::Takeover::No,
            Force::All => apply::Takeover::Always,
            Force::Only(ids) => match ids.get(rid) {
                Some(shown) => apply::Takeover::IfTakesBack(shown.clone()),
                None => apply::Takeover::No,
            },
        }
    }
}

/// The objects a run adopts, each with what its plan says the takeover
/// removes.
pub(crate) type Handovers = HashMap<ResourceId, Removes>;

/// What a plan shows of the fields a takeover removes from an object.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Removes {
    /// This run is the dry run that finds them.
    Asking,
    /// The paths of the fields ([`handover::removed`]). The run removes no
    /// other.
    Fields(Vec<String>),
    /// No dry run asked, so the installer keeps its fields.
    Unasked,
}

impl Removes {
    /// Return the paths of the fields in `removed` that the plan does not
    /// show.
    fn without(&self, removed: Vec<RemovedField>) -> Vec<String> {
        let shown: &[String] = match self {
            Removes::Fields(fields) => fields,
            Removes::Asking | Removes::Unasked => &[],
        };
        let paths = removed.into_iter().map(|field| field.path);
        paths.filter(|path| !shown.contains(path)).collect()
    }
}

/// The part of a temporary name that follows the object's own name.
const TEMPORARY_NAME_MARK: &str = "-kix-dry-run-";

/// Return `manifest` under a name that no object on the cluster has: its
/// own name, cut to leave room, then [`TEMPORARY_NAME_MARK`] and five
/// characters that differ from run to run. The whole name stays within the
/// 63 characters the strictest kinds allow. A refusal the server gives for
/// the manifest shows this name, which says where it comes from.
pub(super) fn under_temporary_name(manifest: &Value) -> Value {
    let name = manifest
        .pointer("/metadata/name")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or_default();
    let hash = crate::manifest::hash::hash_value(&Value::String(format!("{name}{nanos}")));
    let unique: String = hash.chars().take(5).collect();
    let room = 63 - TEMPORARY_NAME_MARK.len() - unique.len();
    let kept: String = name.chars().take(room).collect();
    let mut out = manifest.clone();
    out["metadata"]["name"] = Value::String(format!(
        "{}{TEMPORARY_NAME_MARK}{unique}",
        kept.trim_end_matches(['-', '.'])
    ));
    out
}

/// Live cluster resource I/O for a single deploy run. Constructed with
/// [`KubeResources::new`] for persistent writes, or [`KubeResources::dry_run`]
/// inside [`super::DryRun`].
pub(crate) struct KubeResources {
    client: Client,
    writes: Writes,
    discovery: DiscoveryCache,
    /// The Kix cluster whose orphans a prune deletes.
    cluster: String,
    /// The field manager of `cluster`, which every apply and migration
    /// write of the run names.
    manager: FieldManager,
    /// Which applies take ownership of fields another manager owns.
    force: Force,
    /// The migration writes the plan listed.
    migrations: Migrations,
    /// The objects whose installer's fields the run takes over.
    handovers: Handovers,
    /// The objects of [`Migrations::objects`] the run has not written the
    /// migration write to yet.
    unmigrated: std::sync::Mutex<HashSet<ResourceId>>,
    /// Initialized on the first prune delete, after discovery has settled.
    prune_guard: tokio::sync::OnceCell<PruneGuard>,
    /// Each object the run applied, with the applied hash of the server's
    /// answer, until the record writes them to the revisions
    /// ([`KubeResources::take_applied`]).
    applied: std::sync::Mutex<BTreeMap<AppliedKey, String>>,
    /// Which object hash an applied hash is recorded under, and which
    /// objects get none.
    recording: super::Recording,
}

impl KubeResources {
    pub(crate) fn new(
        client: Client,
        discovery: Vec<(ApiResource, Scope)>,
        cluster: String,
        force: Force,
    ) -> Self {
        Self::with_writes(Writes::Persist, client, discovery, cluster, force)
    }

    /// Create a [`KubeResources`] instance that sends every write with
    /// `dryRun=All`, for [`super::DryRun`].
    pub(super) fn dry_run(
        client: Client,
        discovery: Vec<(ApiResource, Scope)>,
        cluster: String,
        force: Force,
    ) -> Self {
        Self::with_writes(Writes::DryRun, client, discovery, cluster, force)
    }

    fn with_writes(
        writes: Writes,
        client: Client,
        discovery: Vec<(ApiResource, Scope)>,
        cluster: String,
        force: Force,
    ) -> Self {
        Self {
            client,
            writes,
            discovery: Arc::new(RwLock::new(discovery)),
            manager: FieldManager::of(&cluster),
            cluster,
            force,
            migrations: Migrations::default(),
            handovers: Handovers::new(),
            unmigrated: std::sync::Mutex::new(HashSet::new()),
            prune_guard: tokio::sync::OnceCell::new(),
            applied: std::sync::Mutex::new(BTreeMap::new()),
            recording: super::Recording::default(),
        }
    }

    /// Record applied hashes as `recording` says.
    pub(crate) fn with_recording(mut self, recording: super::Recording) -> Self {
        self.recording = recording;
        self
    }

    /// Make the migration writes the plan listed ([`Migrations`]).
    pub(crate) fn with_migrations(mut self, migrations: Migrations) -> Self {
        self.unmigrated = std::sync::Mutex::new(migrations.objects.clone());
        self.migrations = migrations;
        self
    }

    /// Take over the fields of the tool that installed each of `handovers`.
    pub(crate) fn with_handovers(mut self, handovers: Handovers) -> Self {
        self.handovers = handovers;
        self
    }

    /// Return whether the object `rid` still waits for the migration write,
    /// and forget it, so the run writes it once.
    fn take_unmigrated(&self, rid: &ResourceId) -> bool {
        self.unmigrated
            .lock()
            .map(|mut pending| pending.remove(rid))
            .unwrap_or(false)
    }

    /// Return the run's prune guard, made on first use, after discovery has
    /// settled. It also tells the migration write which Kix clusters name
    /// an object.
    async fn guard(&self) -> Result<&PruneGuard, LegacyDomainError> {
        self.prune_guard
            .get_or_try_init(|| async {
                let opened = self.opened().await?;
                Ok::<_, LegacyDomainError>(PruneGuard::new(
                    self.client.clone(),
                    opened,
                    &self.cluster,
                ))
            })
            .await
    }

    /// Write the migration write to the object `rid` of kind `ar`. With
    /// `takes_back`, the write goes on only while a forced apply of the
    /// object would take back what the plan showed
    /// ([`migration_write::Write::takes_back`]).
    async fn migrate(
        &self,
        ar: &ApiResource,
        scope: &Scope,
        rid: &ResourceId,
        takes_back: Option<(&Value, &[crate::cluster::drift::TakenField])>,
    ) -> Result<migration_write::Written, WriteError> {
        let api = self.api_for(ar, scope, rid);
        let resource = rid.display_id();
        let judge = self.guard().await.map_err(|e| WriteError::Tenancy {
            resource: resource.clone(),
            reason: e.to_string(),
        })?;
        migration_write::write(&migration_write::Write {
            api: &api,
            name: &rid.name,
            resource: &resource,
            manager: &self.manager,
            record: self.migrations.record.as_deref(),
            judge,
            takes_back,
        })
        .await
    }

    /// Return the kinds the run's discovery holds now.
    pub(super) async fn discovery(&self) -> Vec<(ApiResource, Scope)> {
        self.discovery.read().await.clone()
    }

    pub(super) fn client(&self) -> &Client {
        &self.client
    }

    /// Return whether writes use `dryRun=All`.
    fn dry(&self) -> bool {
        self.writes == Writes::DryRun
    }

    pub(super) fn cluster(&self) -> &str {
        &self.cluster
    }

    /// Remember that the run applied `manifest` and the server's answer
    /// hashed to `hash`, under the object hash of the build's manifest for
    /// the object. An object of no build of the run is not remembered,
    /// because no revision names it, and neither is one the run applied
    /// without the fields another manager holds.
    pub(super) fn note_applied(&self, manifest: &Value, hash: String) {
        let rid = ResourceId::from_value(manifest);
        if self.recording.unrecorded.contains(&rid) {
            return;
        }
        let Some(object_hash) = self.recording.object_hashes.get(&rid) else {
            return;
        };
        let key = RevisionObject::of_id(object_hash, &rid).applied_key();
        if let Ok(mut applied) = self.applied.lock() {
            applied.insert(key, hash);
        }
    }

    /// Return the objects the run applied since the last call, with their
    /// applied hashes, and forget them.
    pub(super) fn take_applied(&self) -> BTreeMap<AppliedKey, String> {
        self.applied
            .lock()
            .map(|mut applied| std::mem::take(&mut *applied))
            .unwrap_or_default()
    }

    /// Put back `applied`, which [`KubeResources::take_applied`] returned
    /// and a write did not store, so the next write stores it. An entry the
    /// run recorded since wins.
    pub(super) fn give_back_applied(&self, applied: BTreeMap<AppliedKey, String>) {
        if let Ok(mut now) = self.applied.lock() {
            for (object, hash) in applied {
                now.entry(object).or_insert(hash);
            }
        }
    }

    /// Open `Activation` records past the domain gate using the current
    /// discovery cache, since the record CRD can arrive mid-run.
    async fn opened(&self) -> Result<OpenedRecords, LegacyDomainError> {
        let d = self.discovery.read().await;
        Records::open(&self.client, &d)
    }

    /// Return the `Records` handle for lifecycle writes, or an error when the
    /// domain gate rejects retired records.
    ///
    /// The kind is spelled from Kix's constants rather than looked up in the
    /// discovery cache. A run that writes a record holds the deploy lock, and
    /// taking the lock installed the kind, possibly after the run read
    /// discovery.
    pub(super) async fn records(&self) -> Result<Records, LegacyDomainError> {
        self.opened().await?;
        Ok(Records::undiscovered(&self.client))
    }

    /// Look up `rid`'s group and kind in the discovery cache without
    /// refreshing.
    pub(super) async fn cached(&self, rid: &ResourceId) -> Option<(ApiResource, Scope)> {
        let d = self.discovery.read().await;
        discovery::find(&d, &rid.group, &rid.kind).cloned()
    }

    /// Look up `rid`'s group and kind in the discovery cache, and on a miss
    /// ask the cluster afresh whether it serves the kind. A kind found afresh
    /// joins the cache, so the wait for a deleted object finds it.
    async fn served(&self, rid: &ResourceId) -> Result<KindLookup, FetchError> {
        if let Some((ar, scope)) = self.cached(rid).await {
            return Ok(KindLookup::Served(ar, scope));
        }
        let found = discovery::lookup_kind(&self.client, &[], &rid.group, &rid.kind).await?;
        if let KindLookup::Served(ar, scope) = &found {
            let mut d = self.discovery.write().await;
            if discovery::find(&d, &rid.group, &rid.kind).is_none() {
                d.push((ar.clone(), scope.clone()));
            }
        }
        Ok(found)
    }

    /// Look up `manifest`'s group and kind in discovery, refreshing on a
    /// cache miss.
    ///
    /// Dependents of a CRD do not run until the CRD is Ready and discovery
    /// has been refreshed, so the kind is normally in the cache. HA
    /// apiservers can serve discovery from different replicas with a few
    /// hundred ms of skew, so [`Self::refresh_until_found`] retries before
    /// failing the node.
    async fn resolve_kind(&self, manifest: &Value) -> Result<(ApiResource, Scope), ApplyError> {
        let rid = ResourceId::from_value(manifest);
        self.refresh_until_found(&rid)
            .await
            .ok_or(ApplyError::UnknownKind { kind: rid.kind })
    }

    /// Look up `rid`'s group and kind in the cache, refreshing discovery on a
    /// miss up to `REFRESH_ATTEMPTS` times with backoff (under 4 s of waiting
    /// between requests). Each refresh reads the group alone
    /// ([`discovery::discover_groups`]) and merges into the cache.
    async fn refresh_until_found(&self, rid: &ResourceId) -> Option<(ApiResource, Scope)> {
        const REFRESH_ATTEMPTS: u32 = 5;
        const BACKOFF_START: Duration = Duration::from_millis(250);
        const BACKOFF_MAX: Duration = Duration::from_secs(2);
        if let Some(found) = self.cached(rid).await {
            return Some(found);
        }
        let mut delay = BACKOFF_START;
        for attempt in 1..=REFRESH_ATTEMPTS {
            tracing::debug!(
                group = %rid.group,
                kind = %rid.kind,
                attempt,
                "kind missing from discovery cache, refreshing"
            );
            if let Ok(new) = discovery::discover_groups(&self.client, &[rid.group.as_str()]).await {
                let mut d = self.discovery.write().await;
                *d = discovery::merge_discovery(&d, new);
            }
            if let Some(found) = self.cached(rid).await {
                return Some(found);
            }
            if attempt < REFRESH_ATTEMPTS {
                tokio::time::sleep(delay).await;
                delay = (delay * 2).min(BACKOFF_MAX);
            }
        }
        None
    }

    pub(super) fn api_for(
        &self,
        ar: &ApiResource,
        scope: &Scope,
        rid: &ResourceId,
    ) -> Api<DynamicObject> {
        discovery::api_for(&self.client, ar, scope, rid)
    }

    /// Return whether and when the run's apply of `rid` takes ownership of
    /// fields another field manager owns.
    pub(super) fn takeover_of(&self, rid: &ResourceId) -> apply::Takeover {
        self.force.of(rid)
    }

    /// Server-side apply `manifest` as the kind `ar` under the cluster's
    /// manager, taking ownership as `takeover` says, after the migration
    /// write when the plan listed the object. A dry run writes no migration
    /// write, so it applies an object whose entry under `kix` the write would
    /// move under `kix` instead, which owns the same fields until then.
    pub(super) async fn apply_as(
        &self,
        ar: &ApiResource,
        scope: Scope,
        manifest: &Value,
        takeover: apply::Takeover,
    ) -> Result<ApplyResult, ApplyError> {
        let rid = ResourceId::from_value(manifest);
        let legacy;
        let manager = if self.dry() {
            if self.migrations.renamed.contains(&rid) {
                legacy = FieldManager::legacy_for(&self.cluster);
                &legacy
            } else {
                &self.manager
            }
        } else {
            &self.manager
        };
        if !self.dry() && self.take_unmigrated(&rid) {
            // An object the plan forces is written only while its forced
            // apply takes back what the plan showed, so the migration write
            // judges the object it reads first, as the apply does after it.
            let takes_back = match &takeover {
                apply::Takeover::IfTakesBack(shown) => Some((manifest, shown.as_slice())),
                apply::Takeover::No | apply::Takeover::Always => None,
            };
            match self.migrate(ar, &scope, &rid, takes_back).await {
                Ok(_) => {}
                Err(WriteError::ChangedSincePlan { .. }) => {
                    return Err(ApplyError::ChangedSincePlan {
                        resource: rid.display_id(),
                    });
                }
                Err(e) => return Err(ApplyError::Migration(Box::new(e))),
            }
        }
        if let Some(shown) = self.handovers.get(&rid)
            && let Some(previewed) = self
                .take_over(ar, &scope, manifest, &takeover, shown)
                .await?
        {
            return Ok(previewed);
        }
        let result = apply::apply_resource(
            &self.client,
            ar,
            scope,
            manager,
            manifest,
            self.dry(),
            takeover,
        )
        .await?;
        if let Some(hash) = &result.applied_hash {
            self.note_applied(manifest, hash.clone());
        }
        Ok(result)
    }

    /// Move the fields of the tool that installed the object of `manifest`
    /// to this cluster's manager ([`handover`]), so that the apply after it
    /// removes each one the build does not set. A dry run writes nothing and
    /// returns the apply's result instead.
    ///
    /// The object is left alone, and `None` returned, when it is gone, when
    /// Kubernetes is deleting it, or when no installer holds a field of it.
    /// Without force, an apply that would change a field the installer holds
    /// is refused before the move, as for any other manager. A run is
    /// refused when a field would go that `shown`, the plan's list, does not
    /// name. That counts also when an earlier run stopped after it moved the
    /// fields ([`handover::interrupted`]), because the apply then removes
    /// them.
    async fn take_over(
        &self,
        ar: &ApiResource,
        scope: &Scope,
        manifest: &Value,
        takeover: &apply::Takeover,
        shown: &Removes,
    ) -> Result<Option<ApplyResult>, ApplyError> {
        let rid = ResourceId::from_value(manifest);
        let api = self.api_for(ar, scope, &rid);
        let refused = |e| apply::classify_apply_error(&rid, e);
        for _ in 0..handover::ATTEMPTS {
            let read = api.get_opt(&rid.name).await;
            let live = read.map_err(|source| ApplyError::ReadFailed {
                resource: rid.display_id(),
                source,
            })?;
            let Some(live) = live.filter(|o| o.metadata.deletion_timestamp.is_none()) else {
                return Ok(None);
            };
            let Some(moves) = handover::moves(&live, manifest, &self.manager) else {
                return Ok(None);
            };
            if *shown == Removes::Unasked && !handover::interrupted(&live, &self.manager) {
                return Ok(None);
            }
            if *takeover == apply::Takeover::No {
                // The object can hold a mix of the installer's fields and the
                // build's that Kubernetes refuses, which the takeover never
                // writes. Only a conflict counts here.
                let conflict = self.dry_apply(ar, scope, manifest, takeover).await;
                if let Err(
                    e @ (ApplyError::Conflict { .. }
                    | ApplyError::SecretDataConflict { .. }
                    | ApplyError::KixClusterConflict { .. }),
                ) = conflict
                {
                    return Err(e);
                }
            }
            let sent = apply::forced_manifest(manifest, &live, &self.manager);
            let asked = || self.dry_apply(ar, scope, manifest, takeover);
            let result = if moves.pending {
                match handover::preview(&api, &live, &sent, &moves, &self.manager)
                    .await
                    .map_err(refused)?
                {
                    handover::Answer::Done(result) => {
                        serde_json::to_value(&result).unwrap_or(Value::Null)
                    }
                    handover::Answer::Moved => continue,
                }
            } else {
                asked().await?
            };
            let before = serde_json::to_value(&live).unwrap_or(Value::Null);
            let target = handover::target(&before, &sent, &moves);
            let removed = handover::removed(&before, &target, &result);
            if self.dry() {
                let not_kept = crate::cluster::kept::not_kept(&sent, &result);
                return Ok(Some(ApplyResult {
                    action: apply::ApplyAction::Configured,
                    preview: Some(Box::new(apply::ApplyPreview {
                        live: Some(before),
                        result,
                        not_kept: not_kept.clone(),
                        removes: Some(removed),
                    })),
                    not_kept,
                    applied_hash: None,
                }));
            }
            let unseen = |fields: Vec<String>| ApplyError::RemovesMoreThanPlanned {
                resource: rid.display_id(),
                fields,
            };
            let more = shown.without(removed);
            if !more.is_empty() {
                return Err(unseen(more));
            }
            if !moves.pending {
                return Ok(None);
            }
            match handover::write(&api, &live, &moves, &self.manager)
                .await
                .map_err(refused)?
            {
                handover::Answer::Done(_) => {
                    // The removals so far are what Kix computed. The server
                    // can now answer for the apply itself.
                    let result = asked().await?;
                    let more = shown.without(handover::removed(&before, &target, &result));
                    if !more.is_empty() {
                        return Err(unseen(more));
                    }
                    return Ok(None);
                }
                handover::Answer::Moved => continue,
            }
        }
        Err(ApplyError::KeepsChanging {
            resource: rid.display_id(),
        })
    }

    /// Return the object that the API server says the apply of `manifest`
    /// leaves. Nothing is written.
    async fn dry_apply(
        &self,
        ar: &ApiResource,
        scope: &Scope,
        manifest: &Value,
        takeover: &apply::Takeover,
    ) -> Result<Value, ApplyError> {
        let answer = apply::apply_resource(
            &self.client,
            ar,
            scope.clone(),
            &self.manager,
            manifest,
            true,
            takeover.clone(),
        )
        .await?;
        Ok(answer.preview.map_or(Value::Null, |p| p.result))
    }

    /// Ask Kubernetes whether it would accept `manifest` as a new object,
    /// with a dry-run create. The object a replace deletes still exists
    /// when this is asked, and a create under its name would be answered
    /// as a change to it, which Kubernetes refuses. So the manifest is sent
    /// under a name no object has ([`under_temporary_name`]), and the
    /// server checks its schema and runs admission on it. The manifest
    /// leaves out the fields the old object holds and no two objects may
    /// share ([`FixedFields::without_held`]). Every replace
    /// asks this before it deletes, in a dry run and in a real run, so no
    /// run deletes an object whose replacement Kubernetes refuses.
    pub(super) async fn check_new(
        &self,
        ar: &ApiResource,
        scope: Scope,
        manifest: &Value,
    ) -> Result<ApplyResult, ApplyError> {
        apply::apply_resource(
            &self.client,
            ar,
            scope,
            &self.manager,
            &under_temporary_name(&FixedFields::without_held(manifest)),
            true,
            apply::Takeover::No,
        )
        .await
    }

    /// Delete the live object as the first step of a replace.
    /// Returns the resolved kind, the API handle, and, when an object existed
    /// to delete, its uid. A 404 is treated as success because the object is
    /// already absent.
    pub(super) async fn delete_for_replace(
        &self,
        rid: &ResourceId,
        owned: Owned,
    ) -> Result<
        (
            ApiResource,
            Scope,
            Api<DynamicObject>,
            Option<Option<String>>,
        ),
        ReplaceError,
    > {
        let (ar, scope) = self.cached(rid).await.ok_or_else(|| not_discovered(rid))?;
        let api = self.api_for(&ar, &scope, rid);
        let dp = DeleteParams {
            propagation_policy: Some(replace_propagation(owned)),
            dry_run: self.dry(),
            ..Default::default()
        };
        let deleted = match api.delete(&rid.name, &dp).await {
            // The object while it waits for its finalizers, or the status of a
            // delete already done.
            Ok(answer) => Some(answer.either(
                |obj| obj.metadata.uid,
                |status| status.details.map(|d| d.uid).filter(|uid| !uid.is_empty()),
            )),
            Err(kube::Error::Api(ae)) if ae.code == 404 => None,
            Err(e) => return Err(ReplaceError::Delete(e)),
        };
        Ok((ar, scope, api, deleted))
    }
}

#[async_trait]
impl ResourceIo for KubeResources {
    async fn migrate_unchanged(&self, rid: &ResourceId) -> Result<bool, WriteError> {
        if self.dry() || !self.take_unmigrated(rid) {
            return Ok(false);
        }
        let Some((ar, scope)) = self.cached(rid).await else {
            return Ok(false);
        };
        let written = self.migrate(&ar, &scope, rid, None).await?;
        Ok(written != migration_write::Written::NothingToDo)
    }

    fn releases(&self) -> Vec<ResourceId> {
        if self.dry() {
            return Vec::new();
        }
        self.migrations.releases.clone()
    }

    async fn release(&self, rid: &ResourceId) -> Result<bool, String> {
        let Some((ar, scope)) = self.cached(rid).await else {
            return Err(format!(
                "could not release field ownership on {}: the Kubernetes API server does not serve its resource kind",
                rid.display_id()
            ));
        };
        let api = self.api_for(&ar, &scope, rid);
        let Some(live) = api
            .get_opt(&rid.name)
            .await
            .map_err(|e| format!("could not read {}: {e}", rid.display_id()))?
        else {
            return Ok(false);
        };
        let applies = |obj: &DynamicObject| {
            self.manager
                .holds_entry(obj.metadata.managed_fields.as_deref().unwrap_or_default())
        };
        if !applies(&live) {
            return Ok(false);
        }
        let mut metadata = serde_json::json!({ "name": rid.name });
        if let Some(ns) = &live.metadata.namespace {
            metadata["namespace"] = Value::String(ns.clone());
        }
        let nothing = serde_json::json!({
            "apiVersion": ar.api_version,
            "kind": ar.kind,
            "metadata": metadata,
        });
        let after = api
            .patch(
                &rid.name,
                &kube::api::PatchParams::apply(self.manager.name()),
                &kube::api::Patch::Apply(&nothing),
            )
            .await
            .map_err(|e| {
                format!(
                    "could not release this Kix cluster's field ownership on {}, which another Kix cluster still deploys: {e}",
                    rid.display_id()
                )
            })?;
        // The record stops naming the object only once its entry is gone, so
        // judge the object Kubernetes returns rather than the answer's status.
        if applies(&after) {
            return Err(format!(
                "could not release field ownership on {}: Kubernetes kept field manager `{}` in `metadata.managedFields`",
                rid.display_id(),
                self.manager.name()
            ));
        }
        Ok(true)
    }

    async fn prune(
        &self,
        rid: &ResourceId,
        propagation: kube::api::PropagationPolicy,
    ) -> Result<Pruned, DeleteError> {
        let (ar, scope) = match self.served(rid).await.map_err(DeleteError::Discovery)? {
            KindLookup::Served(ar, scope) => (ar, scope),
            KindLookup::NotServed => return Ok(Pruned::NotServed),
        };
        // The guard reads the other clusters' records, so a cluster the
        // domain gate refuses has no guard and nothing is deleted.
        let guard = self.guard().await.map_err(DeleteError::Domain)?;
        let dp = DeleteParams {
            propagation_policy: Some(propagation),
            dry_run: self.dry(),
            ..Default::default()
        };
        // An object that is already absent (`Pruned::Gone`) is a successful
        // prune. Baseline closures from failed runs can include resources that
        // were never created or were already removed, so a 404 must not mark
        // the new Activation Degraded.
        guard
            .delete(&ar, &scope, rid, &dp)
            .await
            .map_err(DeleteError::Prune)
    }

    async fn wait_gone(
        &self,
        rid: &ResourceId,
        uid: Option<&str>,
        timeout: Duration,
        cancel: &CancelToken,
        on_status: OnStatus<'_>,
    ) -> Result<Deletion, ReadError> {
        let (ar, scope) = self.cached(rid).await.ok_or_else(|| not_discovered(rid))?;
        let api = self.api_for(&ar, &scope, rid);
        readiness::wait_gone(&api, &rid.name, uid, timeout, cancel, on_status)
            .await
            .map_err(ReadError::Get)
    }

    async fn apply(
        &self,
        manifest: &Value,
        timeout: Duration,
        cancel: &CancelToken,
        on_status: OnStatus<'_>,
    ) -> Result<ApplyResult, ApplyError> {
        let (ar, scope) = self.resolve_kind(manifest).await?;
        // Wait for any untracked resources expected by the manifest
        // (`kix.run/expects`, see `core/markers.nix`). The creator dependency
        // is already Ready, and this verifies that the expected object exists.
        if let Err((expected, detail)) =
            readiness::wait_for_expectations(&self.client, manifest, EXPECTS_TIMEOUT, cancel).await
        {
            return Err(ApplyError::ExpectationUnmet {
                resource: ResourceId::from_value(manifest).display_id(),
                expected: expected.display(),
                detail,
            });
        }
        let takeover = self.takeover_of(&ResourceId::from_value(manifest));
        let uid = match self.apply_as(&ar, scope.clone(), manifest, takeover).await {
            Err(ApplyError::BeingDeleted { uid, .. }) => uid,
            other => return other,
        };
        let rid = ResourceId::from_value(manifest);
        let api = self.api_for(&ar, &scope, &rid);
        match readiness::wait_gone(&api, &rid.name, uid.as_deref(), timeout, cancel, on_status)
            .await
        {
            // The object is gone, so the apply creates it and takes nothing
            // from another field manager.
            Ok(Deletion::Gone) => {
                self.apply_as(&ar, scope, manifest, apply::Takeover::No)
                    .await
            }
            Ok(Deletion::Stuck(stuck)) => Err(ApplyError::StillBeingDeleted { rid, stuck }),
            Ok(Deletion::Cancelled) => Err(ApplyError::Interrupted {
                resource: rid.display_id(),
            }),
            Err(source) => Err(ApplyError::PatchFailed {
                resource: rid.display_id(),
                source,
            }),
        }
    }

    async fn get_live(&self, rid: &ResourceId) -> Result<Option<Value>, ReadError> {
        // Refresh on a cache miss in case discovery lags behind a CRD apply.
        let (ar, scope) = self
            .refresh_until_found(rid)
            .await
            .ok_or_else(|| not_discovered(rid))?;
        let api = self.api_for(&ar, &scope, rid);
        api.get_opt(&rid.name)
            .await
            .map(|o| o.map(|obj| obj.data))
            .map_err(ReadError::Get)
    }

    async fn replace(
        &self,
        manifest: &Value,
        owned: Owned,
        timeout: Duration,
        cancel: &CancelToken,
    ) -> Result<ApplyResult, ReplaceError> {
        let rid = ResourceId::from_value(manifest);
        let (ar, scope) = self
            .cached(&rid)
            .await
            .ok_or_else(|| not_discovered(&rid))?;
        if let Err(source) = self.check_new(&ar, scope.clone(), manifest).await {
            return Err(ReplaceError::Checked { rid, source });
        }
        let (ar, scope, api, deleted) = self.delete_for_replace(&rid, owned).await?;

        // An object still there after the wait is not applied again, because
        // Kubernetes would refuse the change to its fixed fields.
        if let Some(uid) = deleted {
            let waited =
                readiness::wait_gone(&api, &rid.name, uid.as_deref(), timeout, cancel, |_| {})
                    .await;
            match waited {
                Ok(Deletion::Gone) => {}
                Ok(Deletion::Stuck(stuck)) => {
                    return Err(ReplaceError::StillExists { rid, stuck });
                }
                Ok(Deletion::Cancelled) => return Err(ReplaceError::Cancelled(rid)),
                Err(source) => return Err(ReplaceError::WaitGone { rid, source }),
            }
        }

        // Kix deleted the object, so the apply creates it and takes nothing
        // from another field manager.
        self.apply_as(&ar, scope, manifest, apply::Takeover::No)
            .await
            .map_err(|source| ReplaceError::Create { rid, source })
    }

    async fn wait_ready(
        &self,
        rid: &ResourceId,
        import_target: Option<&ImportTarget>,
        changes: Changes,
        timeout: Duration,
        cancel: &CancelToken,
        on_status: OnStatus<'_>,
    ) -> Result<ReadinessResult, ReadinessError> {
        if let Some(target) = import_target {
            return readiness::wait_for_import_target(
                &self.client,
                target,
                timeout,
                cancel,
                on_status,
            )
            .await;
        }
        let (ar, scope) = match self.cached(rid).await {
            Some(found) => found,
            // The object was just applied, so its kind should be in the cache.
            // If it is missing, report it as a readiness failure.
            None => {
                return Ok(ReadinessResult::Failed {
                    message: not_discovered(rid).to_string(),
                    output: Vec::new(),
                });
            }
        };
        readiness::wait_for_ready(
            &self.client,
            &ar,
            &scope,
            rid,
            changes,
            timeout,
            cancel,
            on_status,
        )
        .await
    }

    /// Read discovery once and merge it into the cache. The CRDs behind the
    /// barrier already waited, under their readiness deadline, until the
    /// API server served their kinds ([`readiness::crd_kind_served`]), so a
    /// group version missing or unavailable here belongs to something else.
    /// Its kinds stay as the cache has them, and the run does not wait for
    /// it.
    async fn rediscover(&self) -> Result<(), FetchError> {
        let new = discovery::discover_available(&self.client).await?;
        let mut d = self.discovery.write().await;
        *d = discovery::merge_discovery(&d, new);
        Ok(())
    }
}

pub(super) fn not_discovered(rid: &ResourceId) -> NotDiscovered {
    NotDiscovered {
        kind: rid.kind.clone(),
    }
}

#[cfg(test)]
mod prune_tests {
    use super::*;
    use crate::cluster::fake_api::FakeApi;
    use crate::manifest::keys;
    use crate::manifest::lifecycle::RECORD_KIND;
    use crate::manifest::types::CLUSTER_SCOPED;
    use serde_json::json;

    /// Deploy's prune deletes through the prune guard: a ClusterRole another
    /// Kix cluster's Active record names stays, one only this cluster's does
    /// not.
    #[tokio::test]
    async fn a_prune_delete_keeps_what_another_cluster_deploys() {
        let rec = |cluster: &str, hash: &str| {
            json!({
                "apiVersion": keys::API_VERSION,
                "kind": RECORD_KIND,
                "metadata": {
                    "name": cluster,
                    "labels": { (keys::CLUSTER_LABEL): cluster },
                    "annotations": { (keys::IDENTITY_HASH): hash },
                },
                "status": { "phase": crate::manifest::lifecycle::PHASE_ACTIVE },
            })
        };
        let role = |name: &str, activations: &str| {
            json!({
                "apiVersion": "rbac.authorization.k8s.io/v1",
                "kind": "ClusterRole",
                "metadata": { "name": name, "annotations": { (keys::ACTIVATIONS): activations } },
            })
        };
        let api = FakeApi::new([
            rec("a", "a1"),
            rec("b", "b1"),
            role("mine", "a1"),
            role("shared", "a1,b1"),
        ]);
        let client = api.client();
        let discovery = discovery::discover_resources(&client).await.unwrap();
        let ops = KubeResources::new(client, discovery.into_resources(), "a".into(), Force::None);
        let rid = |name: &str| ResourceId {
            group: "rbac.authorization.k8s.io".into(),
            kind: "ClusterRole".into(),
            namespace: CLUSTER_SCOPED.into(),
            name: name.into(),
        };
        assert!(matches!(
            ops.prune(&rid("mine"), kube::api::PropagationPolicy::Background)
                .await
                .unwrap(),
            Pruned::Deleted { .. }
        ));
        assert!(matches!(
            ops.prune(&rid("shared"), kube::api::PropagationPolicy::Background)
                .await,
            Ok(Pruned::Kept(_))
        ));
        assert_eq!(api.names("ClusterRole"), vec!["shared"]);
    }

    /// An orphan of a kind the cluster does not serve is reported as not
    /// served rather than failing, while a kind the cached discovery lacks
    /// but the cluster now serves is found afresh and deleted.
    #[tokio::test]
    async fn a_prune_asks_the_cluster_about_a_kind_the_cache_lacks() {
        let api = FakeApi::new([json!({
            "apiVersion": "rbac.authorization.k8s.io/v1",
            "kind": "ClusterRole",
            "metadata": { "name": "mine" },
        })]);
        let client = api.client();
        let discovery: Vec<_> = discovery::discover_resources(&client)
            .await
            .unwrap()
            .into_resources()
            .into_iter()
            .filter(|(ar, _)| ar.kind != "ClusterRole")
            .collect();
        let ops = KubeResources::new(client, discovery, "a".into(), Force::None);
        let rid = |group: &str, kind: &str| ResourceId {
            group: group.into(),
            kind: kind.into(),
            namespace: CLUSTER_SCOPED.into(),
            name: "mine".into(),
        };

        assert_eq!(
            ops.prune(
                &rid("cilium.io", "CiliumNetworkPolicy"),
                kube::api::PropagationPolicy::Background
            )
            .await
            .unwrap(),
            Pruned::NotServed
        );
        assert_eq!(
            ops.prune(
                &rid("rbac.authorization.k8s.io", "Widget"),
                kube::api::PropagationPolicy::Background
            )
            .await
            .unwrap(),
            Pruned::NotServed
        );
        assert!(matches!(
            ops.prune(
                &rid("rbac.authorization.k8s.io", "ClusterRole"),
                kube::api::PropagationPolicy::Background
            )
            .await
            .unwrap(),
            Pruned::Deleted { .. }
        ));
        assert!(api.names("ClusterRole").is_empty());
    }

    /// On a cluster whose records sit under a retired group the guard
    /// cannot tell what other clusters deploy, so the prune refuses rather
    /// than deleting as if there were no records.
    #[tokio::test]
    async fn a_prune_on_an_unmigrated_cluster_deletes_nothing() {
        let api = FakeApi::new([json!({
            "apiVersion": "rbac.authorization.k8s.io/v1",
            "kind": "ClusterRole",
            "metadata": { "name": "mine", "annotations": { (keys::ACTIVATIONS): "a1" } },
        })]);
        api.serve_retired_records();
        let client = api.client();
        let discovery = discovery::discover_resources(&client).await.unwrap();
        let ops = KubeResources::new(client, discovery.into_resources(), "a".into(), Force::None);
        let rid = ResourceId {
            group: "rbac.authorization.k8s.io".into(),
            kind: "ClusterRole".into(),
            namespace: CLUSTER_SCOPED.into(),
            name: "mine".into(),
        };
        let err = ops
            .prune(&rid, kube::api::PropagationPolicy::Background)
            .await
            .unwrap_err()
            .to_string();
        assert!(err.contains("kix migrate domain"), "{err}");
        assert_eq!(api.names("ClusterRole"), vec!["mine"]);
    }
}

#[cfg(test)]
mod apply_tests {
    use super::*;
    use crate::cluster::fake_api::FakeApi;
    use serde_json::json;

    fn held_config_map() -> Value {
        json!({
            "apiVersion": "v1",
            "kind": "ConfigMap",
            "metadata": {
                "name": "cm",
                "namespace": "app",
                "deletionTimestamp": "2026-11-24T15:54:00Z",
                "finalizers": ["example.com/hold"],
            },
            "data": { "old": "yes" },
        })
    }

    fn desired() -> Value {
        json!({
            "apiVersion": "v1",
            "kind": "ConfigMap",
            "metadata": { "name": "cm", "namespace": "app" },
            "data": { "new": "yes" },
        })
    }

    async fn ops(api: &FakeApi) -> KubeResources {
        let client = api.client();
        let discovery = discovery::discover_resources(&client).await.unwrap();
        KubeResources::new(client, discovery.into_resources(), "a".into(), Force::None)
    }

    /// An apply onto an object being deleted waits for it to be gone, then
    /// creates the new object.
    #[tokio::test(start_paused = true)]
    async fn an_apply_waits_for_the_object_being_deleted_then_creates_it() {
        let api = FakeApi::new([held_config_map()]);
        let ops = ops(&api).await;
        let remover = {
            let api = api.clone();
            async move {
                tokio::time::sleep(Duration::from_secs(5)).await;
                api.remove_finalizers("ConfigMap", "cm");
            }
        };
        let (manifest, cancel) = (desired(), CancelToken::new());
        let applied = ops.apply(&manifest, Duration::from_secs(60), &cancel, &|_| {});
        let (applied, ()) = tokio::join!(applied, remover);
        assert_eq!(applied.unwrap().action, apply::ApplyAction::Created);
        let cm = api.object("ConfigMap", "cm").unwrap();
        assert_eq!(cm["data"], json!({ "new": "yes" }));
        assert!(cm["metadata"]["deletionTimestamp"].is_null());
    }

    /// The plan forces the apply of an object that is then being deleted.
    /// Once it is gone, the apply creates it without force, because nothing
    /// is left to take back.
    #[tokio::test(start_paused = true)]
    async fn a_forced_apply_onto_an_object_that_finishes_deleting_creates_it() {
        let api = FakeApi::new([held_config_map()]);
        let client = api.client();
        let discovery = discovery::discover_resources(&client).await.unwrap();
        let taken = crate::cluster::drift::TakenField {
            manager: "kubectl-edit".into(),
            path: ".data.old".into(),
            live: "\"yes\"".into(),
        };
        let force = Force::Only([(ResourceId::from_value(&desired()), vec![taken])].into());
        let ops = KubeResources::new(client, discovery.into_resources(), "a".into(), force);
        let remover = {
            let api = api.clone();
            async move {
                tokio::time::sleep(Duration::from_secs(5)).await;
                api.remove_finalizers("ConfigMap", "cm");
            }
        };
        let before = api.requests().len();
        let (manifest, cancel) = (desired(), CancelToken::new());
        let applied = ops.apply(&manifest, Duration::from_secs(60), &cancel, &|_| {});
        let (applied, ()) = tokio::join!(applied, remover);
        assert_eq!(applied.unwrap().action, apply::ApplyAction::Created);
        assert_eq!(
            api.object("ConfigMap", "cm").unwrap()["data"],
            json!({ "new": "yes" })
        );
        let forced: Vec<String> = api.requests()[before..]
            .iter()
            .filter(|r| r.starts_with("PATCH") && r.contains("force=true"))
            .cloned()
            .collect();
        assert!(forced.is_empty(), "{forced:?}");
    }

    /// Under `--force-conflicts`, an apply whose read of the object fails
    /// is not sent, because without the read Kix cannot leave ceded fields
    /// to their manager.
    #[tokio::test]
    async fn a_forced_apply_whose_read_fails_is_not_sent() {
        let mut live = desired();
        live["data"] = json!({ "old": "yes" });
        let api = FakeApi::new([live]);
        let client = api.client();
        let discovery = discovery::discover_resources(&client).await.unwrap();
        let ops = KubeResources::new(client, discovery.into_resources(), "a".into(), Force::All);
        api.fail_next("/api/v1/namespaces/app/configmaps/cm", 1, 403);
        let err = ops
            .apply(
                &desired(),
                Duration::from_secs(5),
                &CancelToken::new(),
                &|_| {},
            )
            .await
            .unwrap_err();
        assert!(matches!(err, ApplyError::ReadFailed { .. }), "{err}");
        assert_eq!(
            api.object("ConfigMap", "cm").unwrap()["data"],
            json!({ "old": "yes" })
        );
    }

    /// An object that stays past the wait is not applied, and the error is
    /// the stuck message, naming the finalizer.
    #[tokio::test(start_paused = true)]
    async fn an_apply_onto_an_object_that_stays_reports_it_stuck() {
        let api = FakeApi::new([held_config_map()]);
        let ops = ops(&api).await;
        let err = ops
            .apply(
                &desired(),
                Duration::from_secs(10),
                &CancelToken::new(),
                &|_| {},
            )
            .await
            .unwrap_err()
            .to_string();
        assert!(err.starts_with("[K2794] "), "{err}");
        assert!(err.contains("waiting for example.com/hold"), "{err}");
        assert_eq!(
            api.object("ConfigMap", "cm").unwrap()["data"],
            json!({ "old": "yes" })
        );
    }
}

#[cfg(test)]
mod group_tests {
    use super::*;
    use crate::cluster::fake_api::{FakeApi, OTHER_JOB_GROUP};
    use crate::manifest::keys;
    use serde_json::json;

    fn job(api_version: &str, note: &str) -> Value {
        json!({
            "apiVersion": api_version,
            "kind": "Job",
            "metadata": {
                "name": "x",
                "namespace": "app",
                "annotations": { (keys::ACTIVATIONS): "a1" },
            },
            "spec": { "note": note },
        })
    }

    /// Two kinds named `Job` in two groups are read and pruned through each
    /// one's own API, though `/apis` lists the other group before `batch`.
    #[tokio::test]
    async fn reads_and_prunes_go_through_the_api_of_the_ids_group() {
        let other_version = format!("{OTHER_JOB_GROUP}/v1alpha1");
        let api = FakeApi::new([job("batch/v1", "batch"), job(&other_version, "other")]);
        let client = api.client();
        let discovery = discovery::discover_resources(&client).await.unwrap();
        let ops = KubeResources::new(client, discovery.into_resources(), "a".into(), Force::None);
        let rid = |group: &str| ResourceId::from_value(&job(group, ""));

        let note = |live: Option<Value>| live.unwrap()["spec"]["note"].clone();
        let batch = ops.get_live(&rid("batch/v1")).await.unwrap();
        assert_eq!(note(batch), json!("batch"));
        let other = ops.get_live(&rid(&other_version)).await.unwrap();
        assert_eq!(note(other), json!("other"));

        assert!(matches!(
            ops.prune(&rid("batch/v1"), kube::api::PropagationPolicy::Background)
                .await
                .unwrap(),
            Pruned::Deleted { .. }
        ));
        assert!(api.names_of("batch/v1", "Job").is_empty());
        assert_eq!(api.names_of(&other_version, "Job"), vec!["x"]);
    }
}

#[cfg(test)]
mod discovery_tests {
    use super::*;
    use crate::cluster::fake_api::FakeApi;
    use crate::manifest::types::CLUSTER_SCOPED;
    use serde_json::json;

    const RBAC_V1: &str = "/apis/rbac.authorization.k8s.io/v1";

    /// Create a [`KubeResources`] instance over `api` with an empty discovery
    /// cache, modeling a cache before the group is served.
    fn ops(api: &FakeApi) -> KubeResources {
        KubeResources::new(api.client(), Vec::new(), String::new(), Force::None)
    }

    async fn cached(ops: &KubeResources, group: &str, kind: &str) -> bool {
        let rid = ResourceId {
            group: group.into(),
            kind: kind.into(),
            namespace: CLUSTER_SCOPED.into(),
            name: String::new(),
        };
        ops.cached(&rid).await.is_some()
    }

    /// The CRD barrier's refresh reads discovery once and does not wait for
    /// a group version that is missing or whose API does not answer. The
    /// CRDs behind the barrier already waited for their own kinds. A kind
    /// the cache holds stays, and every kind that answered is added.
    #[tokio::test(start_paused = true)]
    async fn rediscover_reads_once_and_keeps_what_did_not_answer() {
        for status in [404, 503] {
            let api = FakeApi::new([]);
            let cluster_role: Vec<(ApiResource, Scope)> =
                discovery::discover_resources(&api.client())
                    .await
                    .unwrap()
                    .into_resources()
                    .into_iter()
                    .filter(|(ar, _)| ar.kind == "ClusterRole")
                    .collect();
            api.fail_next(RBAC_V1, u32::MAX, status);
            let before = api.requests().len();
            let ops = KubeResources::new(api.client(), cluster_role, String::new(), Force::None);
            let start = tokio::time::Instant::now();
            ops.rediscover().await.unwrap();
            assert_eq!(start.elapsed(), std::time::Duration::ZERO, "{status}");
            assert!(cached(&ops, "rbac.authorization.k8s.io", "ClusterRole").await);
            assert!(cached(&ops, "", "ConfigMap").await);
            assert_eq!(api.requests().len() - before, 2, "{status}");
        }
    }

    /// Kind resolution for an apply asks again while the kind's group
    /// version answers 404.
    #[tokio::test(start_paused = true)]
    async fn apply_resolution_waits_out_a_group_version_that_404s() {
        let api = FakeApi::new([]);
        api.fail_next(RBAC_V1, 2, 404);
        let manifest = json!({
            "apiVersion": "rbac.authorization.k8s.io/v1",
            "kind": "ClusterRole",
            "metadata": { "name": "r" },
        });
        let (ar, _) = ops(&api).resolve_kind(&manifest).await.unwrap();
        assert_eq!(ar.kind, "ClusterRole");
    }

    /// `get_live` refreshes on a miss, and the refresh waits out a 404.
    #[tokio::test(start_paused = true)]
    async fn get_live_waits_out_a_group_version_that_404s() {
        let api = FakeApi::new([]);
        api.fail_next(RBAC_V1, 2, 404);
        let rid = ResourceId {
            group: "rbac.authorization.k8s.io".into(),
            kind: "ClusterRole".into(),
            namespace: CLUSTER_SCOPED.into(),
            name: "absent".into(),
        };
        assert_eq!(ops(&api).get_live(&rid).await.unwrap(), None);
    }

    /// A miss for a kind whose group answers is resolved at once when an
    /// unrelated listed group version keeps answering 404.
    #[tokio::test(start_paused = true)]
    async fn get_live_does_not_wait_on_an_unrelated_group_version_that_404s() {
        let api = FakeApi::new([]);
        api.fail_next(
            &format!("/apis/{}/v1alpha1", crate::manifest::keys::DOMAIN),
            u32::MAX,
            404,
        );
        let rid = ResourceId {
            group: "rbac.authorization.k8s.io".into(),
            kind: "ClusterRole".into(),
            namespace: CLUSTER_SCOPED.into(),
            name: "absent".into(),
        };
        let start = tokio::time::Instant::now();
        assert_eq!(ops(&api).get_live(&rid).await.unwrap(), None);
        assert_eq!(start.elapsed(), Duration::ZERO);
    }

    /// An apply takes ownership of another manager's fields only for the
    /// objects the plan labels as reverting drift, so any other conflict
    /// still stops the deploy.
    #[tokio::test]
    async fn only_the_objects_that_revert_drift_are_applied_with_force() {
        let config_map = |name: &str| {
            json!({
                "apiVersion": "v1",
                "kind": "ConfigMap",
                "metadata": { "name": name, "namespace": "app" },
            })
        };
        let api = FakeApi::new([config_map("drifted"), config_map("other")]);
        let client = api.client();
        let discovery = discovery::discover_resources(&client).await.unwrap();
        let (ar, scope) = discovery::find(&discovery, "", "ConfigMap")
            .unwrap()
            .clone();
        let drifted = ResourceId::from_value(&config_map("drifted"));
        let ops = KubeResources::new(
            client,
            discovery.into_resources(),
            "a".into(),
            Force::Only([(drifted, Vec::new())].into()),
        );
        for name in ["drifted", "other"] {
            let manifest = config_map(name);
            let takeover = ops.force.of(&ResourceId::from_value(&manifest));
            ops.apply_as(&ar, scope.clone(), &manifest, takeover)
                .await
                .unwrap();
        }
        let applies: Vec<String> = api
            .requests()
            .into_iter()
            .filter(|r| r.starts_with("PATCH") && !r.contains("dryRun=All"))
            .collect();
        assert_eq!(applies.len(), 2, "{applies:?}");
        assert!(applies[0].contains("/drifted?") && applies[0].contains("force=true"));
        assert!(applies[1].contains("/other?") && !applies[1].contains("force=true"));
    }

    /// A replace whose new object Kubernetes refuses deletes nothing and
    /// returns `ReplaceError::Checked`.
    #[tokio::test]
    async fn a_refused_new_object_stops_the_replace_before_the_delete() {
        let config = json!({
            "apiVersion": "v1",
            "kind": "ConfigMap",
            "metadata": { "name": "store", "namespace": "app" },
            "data": { "k": "v1" },
        });
        let api = FakeApi::new([config.clone()]);
        let client = api.client();
        let discovery = discovery::discover_resources(&client).await.unwrap();
        let ops = KubeResources::new(
            client,
            discovery.into_resources(),
            "a".into(),
            Force::Only(Default::default()),
        );
        api.refuse_names_with("-kix-dry-run-", 403);
        let mut new = config.clone();
        new["data"]["k"] = json!("v2");
        let before = api.requests().len();
        let result = ops
            .replace(
                &new,
                Owned::None,
                Duration::from_secs(5),
                &CancelToken::new(),
            )
            .await;
        assert!(
            matches!(result, Err(ReplaceError::Checked { .. })),
            "{result:?}"
        );
        let requests = &api.requests()[before..];
        assert!(
            !requests.iter().any(|r| r.starts_with("DELETE")),
            "{requests:?}"
        );
        assert_eq!(api.object("ConfigMap", "store").unwrap()["data"]["k"], "v1");
    }

    /// A Job the plan forces as reverting drift is recreated when its last
    /// run failed. Kix deletes it first, so the apply that follows creates
    /// it without force and takes nothing from another manager.
    #[tokio::test]
    async fn a_forced_object_that_is_recreated_is_applied_without_force() {
        let job = json!({
            "apiVersion": "batch/v1",
            "kind": "Job",
            "metadata": { "name": "migrate", "namespace": "app" },
            "spec": { "backoffLimit": 1 },
        });
        let api = FakeApi::new([job.clone()]);
        let client = api.client();
        let discovery = discovery::discover_resources(&client).await.unwrap();
        let rid = ResourceId::from_value(&job);
        let shown = vec![crate::cluster::drift::TakenField {
            manager: "kubectl-edit".into(),
            path: ".spec.backoffLimit".into(),
            live: "3".into(),
        }];
        let ops = KubeResources::new(
            client,
            discovery.into_resources(),
            "a".into(),
            Force::Only([(rid.clone(), shown)].into()),
        );
        let before = api.requests().len();
        let result = ops
            .replace(
                &job,
                Owned::Deleted,
                Duration::from_secs(5),
                &CancelToken::new(),
            )
            .await
            .unwrap();
        assert_eq!(result.action, apply::ApplyAction::Created);
        let requests = &api.requests()[before..];
        assert!(
            requests.iter().any(|r| r.starts_with("DELETE")),
            "{requests:?}"
        );
        // The first apply is the dry-run create under a temporary name.
        let applies: Vec<&String> = requests.iter().filter(|r| r.starts_with("PATCH")).collect();
        assert_eq!(applies.len(), 2, "{requests:?}");
        assert!(applies[0].contains("-kix-dry-run-"), "{requests:?}");
        assert!(applies[1].contains("/migrate?"), "{requests:?}");
        assert!(
            applies.iter().all(|r| !r.contains("force=true")),
            "{requests:?}"
        );
        assert!(api.object("Job", "migrate").is_some());
    }
}
