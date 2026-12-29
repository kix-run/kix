//! Activation CR lifecycle management.
//!
//! The Activation CR is the cluster-level record of what is deployed. This
//! module manages its state machine:
//!
//! A deploy creates a `Deploying` record before applying resources. Completion
//! moves it to `Active` or `Degraded`, a deploy that stops moves it to
//! `Failed`, and a deploy with `--only` that applies everything it selected
//! moves it to `Partial`. A later deploy supersedes the current record, and
//! garbage collection removes superseded records after their resources are
//! pruned.
//!
//! The record is created at the start of the deploy and re-asserted in the
//! final wave. Because its spec lists every `PackageInstance`, its identity
//! hash is the root of the closure's Merkle tree. Creating it early preserves
//! that property while ensuring that a deploy interrupted mid-wave leaves an
//! accurate record of what was attempted so the next deploy can fold its
//! partial state into the baseline.
//!
//! [`Records`] is the sole interface for reading and writing Activation
//! records. Opening [`Records`] runs the legacy-domain check so commands cannot
//! operate on records under a retired API group.

pub mod features;
mod record;
mod retention;

#[cfg(test)]
mod tests;

use std::collections::{BTreeMap, BTreeSet};

use crate::cluster::revision::RevisionMap;
use crate::legacy_domain::{self, LegacyDomainError};
use crate::manifest::keys;
use crate::manifest::lifecycle::{
    PHASE_ACTIVE, PHASE_DEGRADED, PHASE_DEPLOYING, PHASE_FAILED, PHASE_QUEUED, PHASE_SUPERSEDED,
};
use crate::manifest::types::ResourceId;
use kube::{
    api::{Api, DeleteParams, DynamicObject, ListParams, Patch, PatchParams, Preconditions},
    client::Client,
    discovery::{ApiResource, Scope},
};
use serde_json::{Value, json};
use thiserror::Error;

pub use record::{
    FailedRequest, KeptOrphanSource, PartialDeploy, PinnedInterface, Record, WaveRecord,
    WaveStatus, current_record, keep_current_record, new_request,
};
pub use retention::{
    DEFAULT_KEEP_MAX, DEFAULT_KEEP_MIN, RetentionPolicy, RetireReason, Retired, Retirement,
    retire_plan,
};

pub(crate) use record::KeptOrphans;

use record::{
    FAILED_ATTEMPTS_FIELD, FAILED_REQUEST_FIELD, FINISHED_REQUEST_FIELD, PARTIAL_FIELD,
    REQUEST_FIELD, REVISIONS_FIELD, STARTED_REQUEST_FIELD, UNFINISHED_SINCE_FIELD,
    is_current_phase, parse_time, phase_on_abort, phase_on_begin, phase_on_end_partial,
    pick_current, read_phase, sort_newest_first,
};

/// Return whether `phase` makes a record current (`Active` or `Degraded`).
pub(crate) fn phase_is_current(phase: &str) -> bool {
    is_current_phase(phase)
}

/// Return the current record among `records`, chosen as [`Records::active`]
/// chooses it: the most recently deployed `Active` or `Degraded` one.
pub(crate) fn current_among(records: &[Record]) -> Option<&Record> {
    pick_current(
        records
            .iter()
            .filter(|r| is_current_phase(&r.phase))
            .map(|r| {
                (
                    r,
                    r.deployed_at.as_deref().and_then(parse_time),
                    r.name.clone(),
                )
            })
            .collect(),
    )
}

/// Error returned when the API server fails an operation on an Activation
/// record or on the list of records.
#[derive(Error, Debug)]
#[error("failed to {op} {}: {source}", target(.name))]
pub struct RecordsError {
    pub op: &'static str,
    pub name: Option<String>,
    #[source]
    pub source: kube::Error,
}

fn target(name: &Option<String>) -> String {
    match name {
        Some(name) => format!("deploy record '{name}'"),
        None => "deploy records".to_string(),
    }
}

impl RecordsError {
    /// Construct an error for a failed record list operation.
    fn list(source: kube::Error) -> Self {
        RecordsError {
            op: "list",
            name: None,
            source,
        }
    }

    /// Return `true` if the API server refused the request with HTTP 403.
    pub fn forbidden(&self) -> bool {
        matches!(
            crate::cluster::errors::classify(&self.source),
            crate::cluster::errors::FailureClass::Forbidden
        )
    }

    /// Construct an error constructor for a failed `op` on the record `name`.
    fn on(op: &'static str, name: &str) -> impl FnOnce(kube::Error) -> Self {
        let name = name.to_string();
        move |source| RecordsError {
            op,
            name: Some(name),
            source,
        }
    }
}

/// Errors returned by [`Records::open_installed`].
#[derive(Error, Debug)]
pub enum OpenError {
    #[error(transparent)]
    Domain(#[from] LegacyDomainError),

    #[error(
        "no Kix deployment records exist on this Kubernetes cluster (the deployment record resource type is not installed)\n  \
         Nothing was changed on the cluster.\n\n  \
         Why:\n    \
         Either Kix has never deployed to this Kubernetes cluster, or your kubeconfig points at a different cluster than you intended.\n\n  \
         Next (choose one):\n    \
         - Check which cluster your kubeconfig points at (`kubectl config current-context`), or pass `--context <name>` and run the command again.\n    \
         - If this is the right Kubernetes cluster and it has never been deployed with Kix, run its first deploy (which installs the deployment record resource type):\n        \
         kix deploy <cluster>"
    )]
    NotInstalled,
}

/// Return the Activation `ApiResource` under the current API group if present
/// in `discovery`. Callers must still go through [`Records::open`] to enforce
/// the legacy-domain check.
fn served_resource(discovery: &[(ApiResource, Scope)]) -> Option<&ApiResource> {
    super::discovery::find(
        discovery,
        keys::GROUP,
        crate::manifest::lifecycle::RECORD_KIND,
    )
    .map(|(ar, _)| ar)
}

/// Return the Activation `ApiResource` under the current API group, spelled
/// from Kix's own constants rather than discovery, for the listings that run
/// before discovery.
fn record_resource() -> ApiResource {
    let version = keys::API_VERSION
        .rsplit_once('/')
        .map_or(keys::API_VERSION, |(_, v)| v);
    ApiResource::from_gvk_with_plural(
        &kube::api::GroupVersionKind::gvk(
            keys::GROUP,
            version,
            crate::manifest::lifecycle::RECORD_KIND,
        ),
        "activations",
    )
}

/// List the Activation records under the current API group that match
/// `selector`, up to `limit` when given, or none when the Activation CRD is
/// not installed.
async fn list_undiscovered(
    client: &Client,
    selector: &str,
    limit: Option<u32>,
) -> Result<Vec<DynamicObject>, RecordsError> {
    let api: Api<DynamicObject> = Api::all_with(client.clone(), &record_resource());
    let mut lp = ListParams::default().labels(selector);
    if let Some(limit) = limit {
        lp = lp.limit(limit);
    }
    match api.list(&lp).await {
        Ok(list) => Ok(list.items),
        Err(kube::Error::Api(e)) if e.code == 404 => Ok(Vec::new()),
        Err(e) => Err(RecordsError::list(e)),
    }
}

/// Return `true` if any Activation record under the current API group carries
/// `cluster` in its `kix.run/cluster` label, or `false` if none exists or the
/// Activation CRD is not installed.
///
/// Used for CLI argument disambiguation before full discovery runs.
pub async fn records_exist(client: &Client, cluster: &str) -> Result<bool, RecordsError> {
    Ok(
        !list_undiscovered(client, &cluster_selector(cluster), Some(1))
            .await?
            .is_empty(),
    )
}

/// Return whether a deploy of `cluster` has finished on the Kubernetes
/// cluster, or `false` when the Activation CRD is not installed. A record
/// that is still queued, or whose deploy failed, does not count.
pub async fn ever_deployed(client: &Client, cluster: &str) -> Result<bool, RecordsError> {
    Ok(list_undiscovered(client, &cluster_selector(cluster), None)
        .await?
        .iter()
        .any(has_deployed))
}

/// Return the current record of Kix cluster `cluster`, as [`Records::active`]
/// picks it, or `None` when it has none or the Activation CRD is not
/// installed. Runs before discovery.
pub async fn read_current(client: &Client, cluster: &str) -> Result<Option<Record>, RecordsError> {
    let items = list_undiscovered(client, &cluster_selector(cluster), None).await?;
    Ok(current_of(&items, cluster).map(Record::of))
}

/// An Activation record that carries the `kix.run/kubernetes-uid` label: the
/// Kix cluster that deployed it, and the UID its build named.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BoundRecord {
    pub cluster: String,
    pub uid: String,
}

/// Return one Activation record on the Kubernetes cluster, of any Kix
/// cluster, whose build named a `cluster.kubernetes.uid` and finished a
/// deploy ([`has_deployed`]), or `None` when no such record exists or the
/// Activation CRD is not installed. A record that never finished a deploy,
/// such as one the operator failed because its build named another
/// Kubernetes cluster, does not lock the cluster. Runs before discovery.
pub async fn bound_record(client: &Client) -> Result<Option<BoundRecord>, RecordsError> {
    let found = list_undiscovered(client, keys::KUBERNETES_UID, None).await?;
    Ok(found.iter().find(|item| has_deployed(item)).map(|item| {
        let label = |key: &str| {
            item.metadata
                .labels
                .as_ref()
                .and_then(|l| l.get(key))
                .cloned()
                .unwrap_or_default()
        };
        BoundRecord {
            cluster: label(keys::CLUSTER_LABEL),
            uid: label(keys::KUBERNETES_UID),
        }
    }))
}

/// Return whether the deploy of `item` finished: it is current (`Active` or
/// `Degraded`), or it carries `kix.run/deployed-at`, which finalizing a
/// deploy writes and later phases keep.
fn has_deployed(item: &DynamicObject) -> bool {
    is_current_phase(read_phase(item)) || Record::of(item).was_ever_current()
}

const MANAGED_BY_LABEL: &str = "app.kubernetes.io/managed-by";
const MANAGED_BY: &str = "kix";

/// Build the label selector matching all Activation records for `cluster`.
fn cluster_selector(cluster: &str) -> String {
    format!(
        "{MANAGED_BY_LABEL}={MANAGED_BY},{}={cluster}",
        keys::CLUSTER_LABEL
    )
}

/// Client handle for reading and writing Activation records on a Kubernetes
/// cluster.
///
/// Constructed only via [`Records::open`], which verifies that the cluster does
/// not serve records under a retired API group.
#[derive(Clone)]
pub struct Records {
    client: Client,
    resource: ApiResource,
}

/// Result of [`Records::open`] after passing the legacy-domain check: either a
/// [`Records`] handle or `None` when the Activation CRD is not installed.
#[derive(Clone)]
pub struct OpenedRecords(Option<Records>);

impl OpenedRecords {
    /// Return a reference to the [`Records`] handle, or `None` if the cluster
    /// does not serve the Activation kind.
    pub fn records(&self) -> Option<&Records> {
        self.0.as_ref()
    }

    pub fn into_records(self) -> Option<Records> {
        self.0
    }
}

impl From<Records> for OpenedRecords {
    fn from(records: Records) -> Self {
        OpenedRecords(Some(records))
    }
}

/// A Kix cluster's current deploy record, and the newest deploy that failed
/// after it ([`Records::all_current_deploys`]).
#[derive(Debug, Clone)]
pub struct CurrentDeploy {
    /// The `Active` or `Degraded` record.
    pub current: Record,
    /// The newest `Failed` record whose failure came after `current` was
    /// deployed, or `None`.
    pub failed_since: Option<Record>,
    /// Every record of the cluster whose deploy stopped without making it
    /// current, oldest first ([`Records::stopped`]).
    pub stopped: Vec<Record>,
}

/// Return the objects that [`keys::ACCEPTED_REPLACES`] on `activation`
/// lists: the person who handed the record to the operator accepted that a
/// replace of each one deletes its data, or that its data goes back to an
/// older version. A list Kix cannot read accepts nothing.
pub fn accepted_replaces(activation: &DynamicObject) -> BTreeSet<ResourceId> {
    let Some(text) = activation
        .metadata
        .annotations
        .as_ref()
        .and_then(|a| a.get(keys::ACCEPTED_REPLACES))
    else {
        return BTreeSet::new();
    };
    serde_json::from_str(text).unwrap_or_else(|e| {
        tracing::warn!(
            activation = activation.metadata.name.as_deref().unwrap_or(""),
            error = %e,
            "could not parse annotation {} on this Activation record. Kix ignored it and will refuse any replacement that deletes stored data and any build that takes data back to an older version. Run `kix deploy --operator` or `kix rollback --operator` again to rewrite or remove the annotation; pass `--accept-migrations` to allow these changes",
            keys::ACCEPTED_REPLACES,
        );
        BTreeSet::new()
    })
}

impl Records {
    /// Open records spelled from Kix's own constants, without discovery, for
    /// the deploy lock, which runs after the command opened its records
    /// through [`Records::open`].
    pub(crate) fn undiscovered(client: &Client) -> Records {
        Records {
            client: client.clone(),
            resource: record_resource(),
        }
    }

    /// Return the client the records are read and written through.
    pub fn client(&self) -> &Client {
        &self.client
    }

    /// Return the same records, read and written through `client`.
    pub fn through(&self, client: &Client) -> Records {
        Records {
            client: client.clone(),
            resource: self.resource.clone(),
        }
    }

    /// List every record of `cluster` by its `kix.run/cluster` label alone,
    /// the label revisions are listed by. The deploy lock and the cleanup of
    /// revisions decide from this list, so a list that fails, even with a
    /// 404, is an error. Taking the lock installs the record's kind.
    pub(crate) async fn of_cluster(&self, cluster: &str) -> Result<Vec<Record>, RecordsError> {
        let lp = ListParams::default().labels(&format!("{}={cluster}", keys::CLUSTER_LABEL));
        let list = self.api().list(&lp).await.map_err(RecordsError::list)?;
        Ok(list.items.iter().map(Record::of).collect())
    }

    /// Make the phases agree with the head after a deploy stopped between
    /// its commit and its phase writes: give record `current` the phase
    /// `phase`, when one is given, and mark each record in `supersede`
    /// Superseded.
    pub(crate) async fn repair_phases(
        &self,
        current: &str,
        phase: Option<&str>,
        supersede: &[String],
    ) -> Result<(), RecordsError> {
        if let Some(phase) = phase {
            self.patch_status(current, &json!({ "status": { "phase": phase } }))
                .await?;
            tracing::info!(activation = %current, phase, "repaired deployment record phase from ActivationHead");
        }
        for name in supersede {
            self.supersede(name).await?;
        }
        Ok(())
    }

    /// Validate `discovery` against retired API groups and open a [`Records`]
    /// handle if the Activation CRD is served.
    ///
    /// Rejects clusters that still serve Activation records under a retired API
    /// group so that deploy, plan, rollback, gc, health, status, compliance,
    /// and the operator all enforce the domain migration check.
    pub fn open(
        client: &Client,
        discovery: &[(ApiResource, Scope)],
    ) -> Result<OpenedRecords, LegacyDomainError> {
        legacy_domain::check_discovery(discovery)?;
        Ok(OpenedRecords(served_resource(discovery).map(|resource| {
            Records {
                client: client.clone(),
                resource: resource.clone(),
            }
        })))
    }

    /// Open [`Records`] for commands that require the Activation CRD to be
    /// installed, returning [`OpenError::NotInstalled`] when it is absent.
    pub fn open_installed(
        client: &Client,
        discovery: &[(ApiResource, Scope)],
    ) -> Result<Records, OpenError> {
        Self::open(client, discovery)?
            .into_records()
            .ok_or(OpenError::NotInstalled)
    }

    /// Return the Activation `ApiResource` used by the operator's reflector and
    /// controller.
    pub fn watch_resource(&self) -> &ApiResource {
        &self.resource
    }

    /// Return a watch stream over all Activation records for the operator.
    pub fn watcher(
        &self,
        config: kube::runtime::watcher::Config,
    ) -> impl futures::Stream<
        Item = kube::runtime::watcher::Result<kube::runtime::watcher::Event<DynamicObject>>,
    > + Send
    + use<> {
        kube::runtime::watcher(self.api(), config)
    }

    fn api(&self) -> Api<DynamicObject> {
        Api::all_with(self.client.clone(), &self.resource)
    }

    /// List all Activation objects for `cluster` regardless of phase.
    async fn list_of(&self, cluster: &str) -> Result<Vec<DynamicObject>, RecordsError> {
        let lp = ListParams::default().labels(&cluster_selector(cluster));
        Ok(self
            .api()
            .list(&lp)
            .await
            .map_err(RecordsError::list)?
            .items)
    }

    /// List all [`Record`]s for `cluster` in `phase`.
    async fn in_phase(&self, cluster: &str, phase: &str) -> Result<Vec<Record>, RecordsError> {
        Ok(self
            .list_of(cluster)
            .await?
            .iter()
            .filter(|item| read_phase(item) == phase)
            .map(Record::of)
            .collect())
    }

    /// Return the current (`Active` or `Degraded`) record for `cluster`, or
    /// `None` on a first deploy.
    ///
    /// Both `Active` and `Degraded` represent the cluster's current state for
    /// diffing. A `Degraded` activation completed with some resource failures
    /// but remains the most recent description of intended state.
    ///
    /// Excludes `Failed` and `Partial` (which stopped part way and do not
    /// represent the full running closure) and `Deploying` (which is still in
    /// flight).
    pub async fn active(&self, cluster: &str) -> Result<Option<Record>, RecordsError> {
        let items = self.list_of(cluster).await?;
        Ok(current_of(&items, cluster).map(Record::of))
    }

    /// List the records of `cluster` whose deploy stopped without making
    /// them current, `Failed` and `Partial` ones, sorted oldest first so they
    /// fold into the baseline in the order they accumulated.
    pub async fn stopped(&self, cluster: &str) -> Result<Vec<Record>, RecordsError> {
        Ok(stopped_of(&self.list_of(cluster).await?))
    }

    /// List all `Deploying` records for `cluster`, sorted oldest first.
    pub async fn deploying(&self, cluster: &str) -> Result<Vec<Record>, RecordsError> {
        let mut records = self.in_phase(cluster, PHASE_DEPLOYING).await?;
        records.sort_by(|a, b| {
            a.created_at
                .cmp(&b.created_at)
                .then_with(|| a.name.cmp(&b.name))
        });
        Ok(records)
    }

    /// List operator-driven `Queued` records for `cluster`, sorted newest first.
    ///
    /// Filters to records with `spec.source` set (`operator_driven`), which only
    /// the operator writes. CLI-created records have an empty phase between
    /// creation and `begin_deploy`, so filtering by `operator_driven` prevents
    /// the operator from mistaking an in-flight CLI record for a queued job.
    pub async fn queued(&self, cluster: &str) -> Result<Vec<Record>, RecordsError> {
        // Treat an empty phase on an operator-driven record as Queued because
        // newly submitted records have no status subresource yet.
        let mut queued: Vec<Record> = self
            .list_of(cluster)
            .await?
            .iter()
            .map(Record::of)
            .filter(|r| (r.phase == PHASE_QUEUED || r.phase.is_empty()) && r.operator_driven)
            .collect();
        queued.sort_by_key(|r| std::cmp::Reverse(r.created_at));
        Ok(queued)
    }

    /// List all `Superseded` records for `cluster`, sorted most recent first by
    /// [`Record::retention_time`].
    ///
    /// Includes records that were superseded out of `Failed` without ever
    /// completing a deploy so `kix gc` can retire them and prune their hashes
    /// from `kix.run/activations`. Callers selecting a rollback target should
    /// use [`Records::rollback_targets`] instead.
    pub async fn superseded(&self, cluster: &str) -> Result<Vec<Record>, RecordsError> {
        let mut records = self.in_phase(cluster, PHASE_SUPERSEDED).await?;
        sort_newest_first(&mut records);
        Ok(records)
    }

    /// List the `Superseded` and `Failed` records for `cluster` that completed
    /// a deploy ([`Record::was_ever_current`]), sorted most recent first.
    ///
    /// A failed rollback marks its target `Failed`. The target stays in its
    /// place in the list, so the same `kix rollback` tries the same build
    /// again.
    ///
    /// Excludes records that never completed a deploy, because rolling back
    /// to them would apply a state the cluster never ran in full.
    pub async fn rollback_targets(&self, cluster: &str) -> Result<Vec<Record>, RecordsError> {
        let mut records = self.superseded(cluster).await?;
        records.extend(self.in_phase(cluster, PHASE_FAILED).await?);
        records.retain(Record::was_ever_current);
        sort_newest_first(&mut records);
        Ok(records)
    }

    /// Return the deploy receipt from `cluster`'s current record, or `None` if
    /// no current record exists or the record has no receipt.
    pub async fn receipt(&self, cluster: &str) -> Result<Option<Value>, RecordsError> {
        let items = self.list_of(cluster).await?;
        Ok(current_of(&items, cluster).and_then(|current| {
            current
                .data
                .pointer(&format!("/status/{}", keys::RECEIPT_FIELD))
                .cloned()
        }))
    }

    /// Return the `kix.run/identity-hash` of the record named `name`,
    /// `Some("")` if the record exists without that annotation, or `None` if no
    /// such record exists.
    ///
    /// Because a record's name includes only the first 12 characters of the
    /// build's hash, two distinct builds can collide on name; checking the full
    /// identity hash prevents one build from overwriting another's record.
    pub async fn identity_hash_of(&self, name: &str) -> Result<Option<String>, RecordsError> {
        let item = self
            .api()
            .get_opt(name)
            .await
            .map_err(RecordsError::on("get", name))?;
        // Require the current annotation key directly rather than falling back
        // to legacy keys, because a record that passes this check will be
        // overwritten by the current build.
        Ok(item.map(|o| {
            o.metadata
                .annotations
                .as_ref()
                .and_then(|a| a.get(keys::IDENTITY_HASH))
                .cloned()
                .unwrap_or_default()
        }))
    }

    /// List every Activation object on the cluster across all Kix clusters and
    /// phases.
    pub(crate) async fn all(&self) -> Result<Vec<DynamicObject>, RecordsError> {
        Ok(self
            .api()
            .list(&ListParams::default())
            .await
            .map_err(RecordsError::list)?
            .items)
    }

    /// Return the current record of every Kix cluster with records on the
    /// cluster, keyed by cluster name, as [`Records::active`] picks it. A
    /// record without a `kix.run/cluster` label is left out.
    pub async fn all_current(&self) -> Result<BTreeMap<String, Record>, RecordsError> {
        let mut by_cluster: BTreeMap<String, Vec<DynamicObject>> = BTreeMap::new();
        for item in self.all().await? {
            let cluster = item
                .metadata
                .labels
                .as_ref()
                .and_then(|l| keys::get_meta(l, keys::CLUSTER_LABEL))
                .map(str::to_string);
            if let Some(cluster) = cluster {
                by_cluster.entry(cluster).or_default().push(item);
            }
        }
        Ok(by_cluster
            .iter()
            .filter_map(|(cluster, items)| {
                current_of(items, cluster).map(|r| (cluster.clone(), Record::of(r)))
            })
            .collect())
    }

    /// Return the current record of every Kix cluster with one, as
    /// [`Records::all_current`] does, with the newest `Failed` record that
    /// failed after the current record was deployed. Such a record means the
    /// last deploy failed and left the current record in place. It reads
    /// the same one list of records.
    pub async fn all_current_deploys(
        &self,
    ) -> Result<BTreeMap<String, CurrentDeploy>, RecordsError> {
        let mut by_cluster: BTreeMap<String, Vec<DynamicObject>> = BTreeMap::new();
        for item in self.all().await? {
            let cluster = item
                .metadata
                .labels
                .as_ref()
                .and_then(|l| keys::get_meta(l, keys::CLUSTER_LABEL))
                .map(str::to_string);
            if let Some(cluster) = cluster {
                by_cluster.entry(cluster).or_default().push(item);
            }
        }
        Ok(by_cluster
            .iter()
            .filter_map(|(cluster, items)| {
                let current = Record::of(current_of(items, cluster)?);
                let since = current.retention_time();
                let stopped = stopped_of(items);
                let failed_since = stopped
                    .iter()
                    .filter(|r| r.phase == PHASE_FAILED && r.retention_time() > since)
                    .max_by(|a, b| {
                        a.retention_time()
                            .cmp(&b.retention_time())
                            .then_with(|| a.name.cmp(&b.name))
                    })
                    .cloned();
                Some((
                    cluster.clone(),
                    CurrentDeploy {
                        current,
                        failed_since,
                        stopped,
                    },
                ))
            })
            .collect())
    }

    /// Remove [`keys::ACCEPTED_REPLACES`] from record `name`. The list
    /// accepts replaces for one deploy only, so every path that ends a
    /// deploy calls this, and so does a submit that accepts nothing. A
    /// record that does not exist has no list to remove.
    async fn remove_accepted_replaces(&self, name: &str) -> Result<(), RecordsError> {
        let remove = json!({
            "metadata": { "annotations": { (keys::ACCEPTED_REPLACES): null } },
        });
        match self
            .api()
            .patch(name, &PatchParams::default(), &Patch::Merge(&remove))
            .await
        {
            Ok(_) => Ok(()),
            Err(kube::Error::Api(e)) if e.code == 404 => Ok(()),
            Err(e) => Err(RecordsError::on(
                "remove the accepted-replaces annotation from",
                name,
            )(e)),
        }
    }

    /// Remove [`keys::ACCEPTED_REPLACES`] from record `name` after its
    /// deploy ended without finishing and its phase says so. A failure is
    /// logged and not returned, so the outcome stays recorded. The list
    /// stays fail-closed: the next submit rewrites it, and a repair accepts
    /// nothing.
    async fn release_accepted_replaces(&self, name: &str) {
        if let Err(e) = self.remove_accepted_replaces(name).await {
            tracing::warn!(
                activation = %name,
                error = %e,
                "could not remove the accepted-replaces annotation from this Activation record. Kix kept the record's new phase, and the operator ignores this annotation during drift repair and while no request is pending. Running `kix deploy --operator` or `kix rollback --operator` for this build rewrites or removes the annotation",
            );
        }
    }

    async fn patch_status(&self, name: &str, patch: &Value) -> Result<(), RecordsError> {
        self.api()
            .patch_status(name, &PatchParams::default(), &Patch::Merge(patch))
            .await
            .map_err(RecordsError::on("patch", name))?;
        Ok(())
    }

    /// Mark a record Superseded, and clear the `status.partial` that a
    /// `Partial` record has and its `status.revisions`. A Superseded record
    /// keeps no revisions, so a map would name revisions the cleanup may
    /// delete. A later deploy of the record writes its map again.
    pub async fn supersede(&self, name: &str) -> Result<(), RecordsError> {
        self.patch_status(
            name,
            &json!({ "status": {
                "phase": PHASE_SUPERSEDED,
                PARTIAL_FIELD: null,
                REVISIONS_FIELD: null,
            } }),
        )
        .await?;
        tracing::info!(activation = %name, "marked as Superseded");
        Ok(())
    }

    /// Remove `spec.source` from record `name`, the build a Kix operator
    /// deploys for it. The record then reads as one the CLI deployed, which
    /// no operator acts on.
    pub async fn clear_source(&self, name: &str) -> Result<(), RecordsError> {
        self.api()
            .patch(
                name,
                &PatchParams::default(),
                &Patch::Merge(&json!({ "spec": { "source": null } })),
            )
            .await
            .map_err(RecordsError::on("patch", name))?;
        Ok(())
    }

    /// Delete `record` only if its `uid` and `resourceVersion` still match the
    /// object that was read.
    ///
    /// Any update since the listing (such as a rollback making the record
    /// `Active` again) increments `resourceVersion` and causes the API server
    /// to reject the delete with HTTP 409. Preconditions are sent even when
    /// empty so records constructed in memory without server metadata cannot
    /// delete a live object on the cluster.
    pub async fn retire(&self, record: &Record) -> Result<(), RecordsError> {
        let dp = DeleteParams {
            preconditions: Some(Preconditions {
                uid: Some(record.uid.clone()),
                resource_version: Some(record.resource_version.clone()),
            }),
            ..Default::default()
        };
        self.api()
            .delete(&record.name, &dp)
            .await
            .map_err(RecordsError::on("delete", &record.name))?;
        Ok(())
    }

    /// Clear `status.orphansKeptFrom` on `record` after its orphans have
    /// been deleted, and in the same write remove the kept-orphans revision
    /// from its map, which lists the same objects. A map this release
    /// cannot read is left as it is.
    pub async fn clear_orphans_kept_from(&self, record: &Record) -> Result<(), RecordsError> {
        let mut status = json!({ keys::ORPHANS_KEPT_FROM_FIELD: Value::Null });
        if let Some(Ok(_)) = &record.revisions {
            status[REVISIONS_FIELD] = json!({ "keptOrphans": null });
        }
        self.patch_status(&record.name, &json!({ "status": status }))
            .await
    }

    /// Write `map` as the revision map of record `name`, replacing any
    /// earlier one. Create the revisions it names before this write.
    pub(crate) async fn name_revisions(
        &self,
        name: &str,
        map: &RevisionMap,
    ) -> Result<(), RecordsError> {
        self.patch_status(
            name,
            &json!({ "status": { REVISIONS_FIELD: map.to_value() } }),
        )
        .await
    }

    /// Name `revision` as the kept-orphans revision in the map of record
    /// `name`, and leave the rest of the map as it is. Create the revision
    /// before this write, so the map names only revisions that exist. The
    /// map then names a revision in this release's format, so the write
    /// sets the map's format too.
    pub async fn name_kept_orphans(&self, name: &str, revision: &str) -> Result<(), RecordsError> {
        self.patch_status(
            name,
            &json!({ "status": { REVISIONS_FIELD: {
                "format": crate::cluster::revision::MAP_FORMAT,
                "keptOrphans": revision,
            } } }),
        )
        .await
    }

    /// Verify that the client has permission to list Activation records.
    pub async fn reachable(&self) -> Result<(), RecordsError> {
        self.api()
            .list(&ListParams::default().limit(1))
            .await
            .map_err(RecordsError::list)?;
        Ok(())
    }

    /// Fetch the [`Record`] named `name`, returning `None` if it does not exist.
    pub async fn get(&self, name: &str) -> Result<Option<Record>, RecordsError> {
        let item = self
            .api()
            .get_opt(name)
            .await
            .map_err(RecordsError::on("get", name))?;
        Ok(item.as_ref().map(Record::of))
    }

    /// Create or update an Activation record for the operator to deploy from
    /// `source_path` on `cluster`.
    ///
    /// Leaves `status.phase` unset so the operator treats the record as `Queued`
    /// and advances it through `Deploying` to `Active`. `kubernetes_uid` is
    /// the build's `cluster.kubernetes.uid`, written as the
    /// `kix.run/kubernetes-uid` label when the build names one. `built` is
    /// the build's own record ([`crate::eval::store_graph::StoreGraph::record`]). Its `spec` goes in
    /// the record, as it does when the CLI deploys the build itself, so a
    /// platform's record names its consumers and a consumer's its platform.
    ///
    /// `accepted` lists the objects whose replace deletes their data, or
    /// whose data goes back to an older version, and that the person who
    /// submits the record accepted. It is written as
    /// [`keys::ACCEPTED_REPLACES`], and a submit that accepts none removes
    /// the annotation, whoever wrote it.
    #[allow(clippy::too_many_arguments)]
    pub async fn submit(
        &self,
        name: &str,
        cluster: &str,
        source_path: &str,
        identity_hash: Option<&str>,
        kubernetes_uid: Option<&str>,
        built: Option<&Value>,
        request: &str,
        accepted: &BTreeSet<ResourceId>,
    ) -> Result<(), RecordsError> {
        let mut spec = built
            .and_then(|record| record["spec"].as_object().cloned())
            .unwrap_or_default();
        spec.insert("cluster".into(), json!(cluster));
        spec.insert(
            "source".into(),
            json!({ "type": "storePath", "path": source_path }),
        );
        spec.insert(REQUEST_FIELD.into(), json!(request));
        let mut annotations = serde_json::Map::new();
        if !accepted.is_empty() {
            annotations.insert(
                keys::ACCEPTED_REPLACES.to_string(),
                Value::String(json!(accepted).to_string()),
            );
        }
        if let Some(hash) = identity_hash {
            annotations.insert(
                keys::IDENTITY_HASH.to_string(),
                Value::String(hash.to_string()),
            );
        }
        annotations.insert(
            keys::BUILT_VIA.to_string(),
            Value::String(source_path.to_string()),
        );
        let mut labels = serde_json::Map::new();
        labels.insert(
            "app.kubernetes.io/managed-by".to_string(),
            Value::String("kix".to_string()),
        );
        labels.insert(
            keys::CLUSTER_LABEL.to_string(),
            Value::String(cluster.to_string()),
        );
        if let Some(uid) = kubernetes_uid {
            labels.insert(
                keys::KUBERNETES_UID.to_string(),
                Value::String(uid.to_string()),
            );
        }

        let patch = json!({
            "apiVersion": keys::API_VERSION,
            "kind": crate::manifest::lifecycle::RECORD_KIND,
            "metadata": {
                "name": name,
                "labels": labels,
                "annotations": annotations,
            },
            "spec": spec,
        });
        // The apply leaves alone a list another field manager wrote, such
        // as one added with kubectl, so a submit that accepts nothing removes
        // the list by name. It goes before the apply, because the apply's new
        // request wakes the operator, which must not read an old list. A
        // record that does not exist yet has no list to remove.
        if accepted.is_empty() {
            self.remove_accepted_replaces(name).await?;
        }
        self.api()
            .patch(
                name,
                &PatchParams::apply("kix-cli").force(),
                &Patch::Apply(&patch),
            )
            .await
            .map_err(RecordsError::on("apply", name))?;
        Ok(())
    }

    /// Record that the operator started `request` on record `name`, and
    /// clear the count of failed attempts, so each request starts from zero.
    pub async fn start_request(&self, name: &str, request: &str) -> Result<(), RecordsError> {
        self.patch_status(
            name,
            &json!({ "status": { STARTED_REQUEST_FIELD: request, FAILED_ATTEMPTS_FIELD: null } }),
        )
        .await
    }

    /// Queue record `name` again for the operator's `request`, record that
    /// the operator started it, and clear the count of failed attempts and
    /// the `status.partial` of a `Partial` record. The operator then deploys
    /// the record as it deploys a new one.
    pub async fn requeue(&self, name: &str, request: &str) -> Result<(), RecordsError> {
        self.patch_status(
            name,
            &json!({ "status": {
                "phase": PHASE_QUEUED,
                STARTED_REQUEST_FIELD: request,
                FAILED_ATTEMPTS_FIELD: null,
                PARTIAL_FIELD: null,
            } }),
        )
        .await
    }

    /// Record that the operator finished the run of `request` on record
    /// `name`.
    pub async fn finish_request(&self, name: &str, request: &str) -> Result<(), RecordsError> {
        self.patch_status(
            name,
            &json!({ "status": { FINISHED_REQUEST_FIELD: request } }),
        )
        .await
    }

    /// Record that the operator could not finish the run of `request` on
    /// record `name`, which stays current, because of `reason`. A command
    /// waiting on the request reads this as its answer. A Kix that does not
    /// know the field keeps waiting, because `status.finishedRequest` does
    /// not change.
    pub async fn fail_request(
        &self,
        name: &str,
        request: &str,
        reason: &str,
    ) -> Result<(), RecordsError> {
        self.patch_status(
            name,
            &json!({ "status": { FAILED_REQUEST_FIELD: {
                "request": request,
                "reason": reason,
                "at": chrono::Utc::now().to_rfc3339(),
            } } }),
        )
        .await
    }

    /// Write a deploy receipt to `name`'s status subresource via merge patch.
    pub async fn write_receipt(&self, name: &str, receipt: &Value) -> Result<(), RecordsError> {
        self.patch_status(name, &json!({ "status": { keys::RECEIPT_FIELD: receipt } }))
            .await
    }

    /// Write [`keys::WITHDRAWN_KIX`] onto `name`, so the record shows that a
    /// withdrawn Kix submitted it on purpose.
    pub async fn note_withdrawn_kix(
        &self,
        name: &str,
        version: &crate::version::Version,
    ) -> Result<(), RecordsError> {
        let patch = json!({
            "metadata": { "annotations": { keys::WITHDRAWN_KIX: version.release() } }
        });
        self.api()
            .patch(name, &PatchParams::default(), &Patch::Merge(&patch))
            .await
            .map_err(RecordsError::on("patch", name))?;
        Ok(())
    }

    /// Set `metadata.finalizers` on `name`.
    pub async fn set_finalizers(
        &self,
        name: &str,
        finalizers: &[String],
    ) -> Result<(), RecordsError> {
        let patch = json!({ "metadata": { "finalizers": finalizers } });
        self.api()
            .patch(name, &PatchParams::default(), &Patch::Merge(&patch))
            .await
            .map_err(RecordsError::on("patch", name))?;
        Ok(())
    }

    /// Supersede the previous activation and finalize the new one as `Active`
    /// or `Degraded`: [`Records::record_finish`], then
    /// [`Records::settle_phases`]. A run that holds the deploy lock commits
    /// the deploy on the lock between the two.
    #[allow(clippy::too_many_arguments)]
    #[cfg(test)]
    pub(crate) async fn finalize_deploy(
        &self,
        cluster_name: &str,
        new_activation_name: &str,
        old_activation: Option<&Record>,
        had_failures: bool,
        receipt: Option<&Value>,
        consumed_failed: &[String],
    ) -> Result<(), RecordsError> {
        self.record_finish(
            cluster_name,
            new_activation_name,
            old_activation,
            receipt,
            None,
        )
        .await?;
        self.settle_phases(
            new_activation_name,
            old_activation,
            had_failures,
            consumed_failed,
        )
        .await
    }

    /// Write what a finished deploy did onto its record, before the deploy
    /// becomes current: the predecessor link, deployment timestamp, cluster
    /// label, and receipt. Remove [`keys::ACCEPTED_REPLACES`]. Clear
    /// `status.orphansKeptFrom`, which an earlier
    /// release wrote on a record deployed again under the same name.
    /// `revisions`, when given, replaces `status.revisions`, and a map that
    /// names no kept orphans clears an earlier `keptOrphans`.
    pub(crate) async fn record_finish(
        &self,
        cluster_name: &str,
        new_activation_name: &str,
        old_activation: Option<&Record>,
        receipt: Option<&Value>,
        revisions: Option<&RevisionMap>,
    ) -> Result<(), RecordsError> {
        let now = chrono::Utc::now().to_rfc3339();

        // Patch lifecycle annotations with a merge patch so the identity hash
        // and other annotations written during apply are preserved.
        let mut annotations = serde_json::Map::new();
        annotations.insert(keys::DEPLOYED_AT.to_string(), Value::String(now));
        if let Some(old) = old_activation
            && let Some(ref hash) = old.identity_hash
        {
            annotations.insert(keys::PREVIOUS.to_string(), Value::String(hash.clone()));
        }

        let spec_patch = json!({
            "metadata": {
                "labels": {
                    MANAGED_BY_LABEL: MANAGED_BY,
                    keys::CLUSTER_LABEL: cluster_name,
                },
                "annotations": annotations,
            },
            "spec": {
                "cluster": cluster_name,
            },
        });
        self.api()
            .patch(
                new_activation_name,
                &PatchParams::default(),
                &Patch::Merge(&spec_patch),
            )
            .await
            .map_err(RecordsError::on("patch", new_activation_name))?;
        self.remove_accepted_replaces(new_activation_name).await?;

        let mut status = serde_json::Map::new();
        if let Some(old) = old_activation {
            status.insert("previousActivation".to_string(), json!(old.name));
        }
        if let Some(receipt) = receipt {
            status.insert(keys::RECEIPT_FIELD.to_string(), receipt.clone());
        }
        // The whole build is deployed now.
        status.insert(PARTIAL_FIELD.to_string(), Value::Null);
        status.insert(keys::ORPHANS_KEPT_FROM_FIELD.to_string(), Value::Null);
        if let Some(map) = revisions {
            status.insert(REVISIONS_FIELD.to_string(), map.to_value());
        }
        self.patch_status(new_activation_name, &json!({ "status": status }))
            .await
    }

    /// Set the phases of a finished deploy: mark the previous record and the
    /// `Failed` records consumed by this plan `Superseded`, and the new one
    /// `Active` or `Degraded`. A deploy without failures also removes
    /// `status.unfinishedSince`. Only a deploy or rollback of the whole build
    /// gets here, so `--only` and a drift repair leave that field alone.
    pub(crate) async fn settle_phases(
        &self,
        new_activation_name: &str,
        old_activation: Option<&Record>,
        had_failures: bool,
        consumed_failed: &[String],
    ) -> Result<(), RecordsError> {
        if let Some(old) = old_activation {
            self.supersede(&old.name).await?;
        }

        // Supersede Failed records folded into this plan, skipping the record
        // being finalized (which shares a name when retrying the same closure).
        // Failures here are logged rather than failing the deploy after all
        // resources have been applied.
        for name in consumed_failed {
            if name == new_activation_name {
                continue;
            }
            if let Err(e) = self.supersede(name).await {
                tracing::warn!(
                    activation = %name,
                    error = %e,
                    "could not supersede a consumed Failed record",
                );
            }
        }

        let (new_phase, status) = if had_failures {
            (PHASE_DEGRADED, json!({ "phase": PHASE_DEGRADED }))
        } else {
            let status = json!({ "phase": PHASE_ACTIVE, UNFINISHED_SINCE_FIELD: null });
            (PHASE_ACTIVE, status)
        };
        self.patch_status(new_activation_name, &json!({ "status": status }))
            .await?;

        tracing::info!(activation = %new_activation_name, phase = new_phase, "finalized");

        Ok(())
    }

    /// Read one record's `status.phase`, or `""` when it has none yet.
    async fn phase_of(&self, name: &str) -> Result<String, RecordsError> {
        let item = self
            .api()
            .get(name)
            .await
            .map_err(RecordsError::on("get", name))?;
        Ok(read_phase(&item).to_string())
    }

    /// Set the Activation phase to `Deploying`, initialize wave counters, and
    /// write the revisions the deploy is made of.
    ///
    /// Called at the start of the apply loop after the record is created. Sets
    /// `status.phase = Deploying` and `status.totalWaves = total_waves`, unless
    /// the record is already current (see [`phase_on_begin`]), in which case
    /// only the wave counters and failure field are reset.
    ///
    /// Also clears `status.partial`, since the record now describes this
    /// run, and returns the instances it named. A run with `--only` passes
    /// them to [`Records::end_partial`], so a second such deploy of the same
    /// build adds to the list. A run that stops ends `Failed` with no
    /// `status.partial`.
    ///
    /// Also sets `status.unfinishedSince`, unless an earlier run left it.
    /// A run that fails or dies leaves it there, on a current record too,
    /// so the next deploy of the build checks its objects
    /// ([`Record::ended_well`]).
    ///
    /// `revisions` goes to `status.revisions` in the same write as the
    /// phase. The caller creates the revisions before this write, so a
    /// record names only revisions that exist. The `keptOrphans` entry is
    /// left as it is, because only a finished deploy changes it
    /// ([`Records::record_finish`]).
    ///
    /// Before that write, give the record the labels it lacks, so the
    /// cleanup of revisions, which lists records by `kix.run/cluster`, sees
    /// it. A record the operator deploys may have been written without them.
    pub(crate) async fn begin_deploy(
        &self,
        activation_name: &str,
        cluster: &str,
        total_waves: usize,
        revisions: Option<&RevisionMap>,
    ) -> Result<Vec<String>, RecordsError> {
        let item = self
            .api()
            .get(activation_name)
            .await
            .map_err(RecordsError::on("get", activation_name))?;
        let labels = item.metadata.labels.clone().unwrap_or_default();
        let wanted = [
            (MANAGED_BY_LABEL, MANAGED_BY),
            (keys::CLUSTER_LABEL, cluster),
        ];
        if wanted
            .iter()
            .any(|(key, value)| labels.get(*key).map(String::as_str) != Some(*value))
        {
            let labels: serde_json::Map<String, Value> = wanted
                .iter()
                .map(|(key, value)| ((*key).to_string(), json!(value)))
                .collect();
            self.api()
                .patch(
                    activation_name,
                    &PatchParams::default(),
                    &Patch::Merge(&json!({ "metadata": { "labels": labels } })),
                )
                .await
                .map_err(RecordsError::on("patch", activation_name))?;
        }
        let current = read_phase(&item);
        let earlier_only = Record::of(&item)
            .partial
            .map(|p| p.only)
            .unwrap_or_default();

        let mut status = serde_json::Map::new();
        if let Some(phase) = phase_on_begin(current) {
            status.insert("phase".to_string(), json!(phase));
        }
        status.insert("totalWaves".to_string(), json!(total_waves));
        status.insert("waves".to_string(), json!([]));
        // Clear any failure status from a prior attempt on the same record.
        status.insert("failure".to_string(), Value::Null);
        status.insert(PARTIAL_FIELD.to_string(), Value::Null);
        if Record::of(&item).unfinished_since.is_none() {
            let now = chrono::Utc::now().to_rfc3339();
            status.insert(UNFINISHED_SINCE_FIELD.to_string(), json!(now));
        }
        if let Some(map) = revisions {
            let mut value = map.to_value();
            // A map without kept orphans keeps the ones the record names.
            if map.kept_orphans.is_none()
                && let Some(fields) = value.as_object_mut()
            {
                fields.remove("keptOrphans");
            }
            status.insert(REVISIONS_FIELD.to_string(), value);
        }

        self.patch_status(activation_name, &json!({ "status": status }))
            .await?;
        Ok(earlier_only)
    }

    /// Mark a `Queued` record `Failed` with `reason` before the operator
    /// applies anything from it, such as when its build is bound to another
    /// Kubernetes cluster. Leaves a record that has already left `Queued`
    /// alone.
    pub async fn fail_queued(&self, name: &str, reason: &str) -> Result<(), RecordsError> {
        let current = self.phase_of(name).await?;
        if !(current.is_empty() || current == PHASE_QUEUED) {
            tracing::debug!(activation = %name, phase = %current, "not Queued; left as is");
            return Ok(());
        }
        self.patch_status(
            name,
            &json!({
                "status": {
                    "phase": PHASE_FAILED,
                    "failure": {
                        "reason": reason,
                        "at": chrono::Utc::now().to_rfc3339(),
                    },
                },
            }),
        )
        .await?;
        tracing::info!(activation = %name, reason, "marked as Failed before applying");
        self.release_accepted_replaces(name).await;
        Ok(())
    }

    /// Mark a record `Failed` when its deploy stops before finalizing.
    ///
    /// Transitions the phase only if [`phase_on_abort`] permits it, so an
    /// aborted re-deploy of the currently `Active` closure leaves the `Active`
    /// record intact.
    pub(crate) async fn fail_deploy(
        &self,
        activation_name: &str,
        reason: &str,
    ) -> Result<(), RecordsError> {
        let current = self.phase_of(activation_name).await?;
        let Some(phase) = phase_on_abort(&current) else {
            tracing::debug!(
                activation = %activation_name,
                phase = %current,
                "deploy aborted but the record is not ours to fail",
            );
            return Ok(());
        };

        let status_patch = json!({
            "status": {
                "phase": phase,
                "failure": {
                    "reason": reason,
                    "at": chrono::Utc::now().to_rfc3339(),
                },
            },
        });
        self.patch_status(activation_name, &status_patch).await?;

        tracing::info!(activation = %activation_name, reason, "marked as Failed");
        self.release_accepted_replaces(activation_name).await;
        Ok(())
    }

    /// End a deploy with `--only` that applied every object it selected of
    /// record `name`'s build. `only` names the instances it applied, joined
    /// with those that [`Records::begin_deploy`] returned.
    ///
    /// When the run moved the record to `Deploying`, mark it `Partial` with
    /// `status.partial` naming the instances. The next plan folds what the
    /// record applied into its baseline, so the next deploy applies the rest
    /// of the build. A record that is current, because the build is the one
    /// the cluster runs, keeps its phase, as [`phase_on_end_partial`]
    /// decides.
    pub(crate) async fn end_partial(
        &self,
        name: &str,
        only: &[String],
    ) -> Result<(), RecordsError> {
        let current = self.phase_of(name).await?;
        let Some(phase) = phase_on_end_partial(&current) else {
            tracing::debug!(activation = %name, phase = %current, "partial deploy of a record that is not Deploying; phase left as is");
            return Ok(());
        };
        let mut names = only.to_vec();
        names.sort();
        names.dedup();
        self.patch_status(
            name,
            &json!({
                "status": {
                    "phase": phase,
                    PARTIAL_FIELD: {
                        "only": names,
                        "at": chrono::Utc::now().to_rfc3339(),
                    },
                },
            }),
        )
        .await?;
        tracing::info!(activation = %name, "marked as Partial");
        self.release_accepted_replaces(name).await;
        Ok(())
    }

    /// Record that the operator's attempt number `attempts` to deploy record
    /// `name` failed with `reason`. With `give_up`, also mark the record
    /// `Failed` when it is `Queued`, or when [`phase_on_abort`] permits it, as
    /// [`Records::fail_deploy`] does. A record is still `Queued` when the
    /// attempt failed before the deploy began, such as when the operator
    /// could not read its build. Return whether the record is now `Failed`.
    pub async fn fail_attempt(
        &self,
        name: &str,
        attempts: u32,
        reason: &str,
        give_up: bool,
    ) -> Result<bool, RecordsError> {
        let mut status = serde_json::Map::new();
        status.insert(FAILED_ATTEMPTS_FIELD.to_string(), json!(attempts));
        status.insert(
            "failure".to_string(),
            json!({ "reason": reason, "at": chrono::Utc::now().to_rfc3339() }),
        );
        let failed = if give_up {
            let current = self.phase_of(name).await?;
            let phase = if current == PHASE_QUEUED {
                Some(PHASE_FAILED)
            } else {
                phase_on_abort(&current)
            };
            if let Some(phase) = phase {
                status.insert("phase".to_string(), json!(phase));
            }
            phase.is_some()
        } else {
            false
        };
        self.patch_status(name, &json!({ "status": status }))
            .await?;
        if failed {
            self.release_accepted_replaces(name).await;
        }
        Ok(failed)
    }

    /// Record the completion status of waves on the Activation CR.
    ///
    /// Patches `status.waves` with the full accumulated list tracked in memory
    /// by the caller, avoiding a GET-before-PATCH round-trip.
    pub(crate) async fn record_waves(
        &self,
        activation_name: &str,
        waves: &[WaveRecord],
    ) -> Result<(), RecordsError> {
        let wave_json: Vec<Value> = waves
            .iter()
            .map(|w| {
                json!({
                    "wave": w.wave_index,
                    "status": w.status.as_str(),
                    "resources": w.resource_count,
                    "applied": w.applied,
                    "failed": w.failed,
                })
            })
            .collect();
        self.patch_status(
            activation_name,
            &json!({ "status": { "waves": wave_json } }),
        )
        .await
    }
}

/// Return the records among `items` whose deploy stopped without making
/// them current ([`Record::is_stopped`]), sorted oldest first so they fold
/// into a baseline in the order they accumulated.
fn stopped_of(items: &[DynamicObject]) -> Vec<Record> {
    let mut records: Vec<Record> = items
        .iter()
        .map(Record::of)
        .filter(Record::is_stopped)
        .collect();
    records.sort_by(Record::stopped_order);
    records
}

/// Return the current record for `cluster` from `items`, logging a warning if
/// multiple `Active` or `Degraded` records exist.
fn current_of<'a>(items: &'a [DynamicObject], cluster: &str) -> Option<&'a DynamicObject> {
    let current: Vec<&DynamicObject> = items
        .iter()
        .filter(|item| is_current_phase(read_phase(item)))
        .collect();
    if current.len() > 1 {
        let names: Vec<&str> = current
            .iter()
            .map(|r| r.metadata.name.as_deref().unwrap_or_default())
            .collect();
        tracing::warn!(
            cluster = %cluster,
            records = ?names,
            "more than one Active or Degraded record; using the most recently deployed",
        );
    }
    current_record(current)
}
