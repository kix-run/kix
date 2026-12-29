//! Readiness polling for Kubernetes resources.
//!
//! Provides per-kind readiness checks with generation guards for workloads and
//! custom resources, used by `kix deploy` to wait for resources to become ready
//! after apply.
//!
//! Also handles import marker `PackageInstance` resources whose readiness is
//! defined as the external resource existing on the cluster and passing
//! the same per-kind readiness checks as managed resources. Used to gate waves
//! on CRDs installed by operators outside Kix (such as StackGres `INSTALL_CRDS=true`)
//! and on platform-provided workloads (such as the CoreDNS `Deployment`).
//! See [`ImportTarget`] and [`wait_for_import_target`].

mod declared;
mod deletion;
mod identity;
mod imports;
mod terminal;
#[cfg(test)]
mod tests;

use std::time::Duration;

use chrono::{DateTime, Utc};
use kube::{
    api::{Api, DynamicObject},
    client::Client,
    discovery::{ApiResource, Scope},
};
use serde_json::Value;
use thiserror::Error;
use tokio::time::Instant;

use super::cancel::CancelToken;
use super::discovery;
use crate::manifest::kinds;
use crate::manifest::types::ResourceId;
use crate::text::printable;

pub(crate) use declared::served_crd_versions;
pub use declared::{
    check_readiness, declared_rule, dependents_wait_for_existence, has_declared_readiness,
    is_immediate, is_immediate_kind, manifest_declares_readiness, not_ready_reason,
};
pub use deletion::{
    Controller, ControllerState, DeletePath, Deletion, Runner, STUCK_DELETE_ID, Stuck,
    controller_state, cycle_reason, deletion_reason, finalizers_of, held_back_reason,
    stuck_explanation, stuck_message,
};
pub use imports::{ImportTarget, MalformedMarker, import_target_from_manifest};
pub use terminal::{
    PullError, RolloutPods, TerminalReason, classify_pod_terminal, classify_pull_error,
    classify_workload_terminal, is_rollout, live_not_ready_reason, rollout_not_ready_reason,
    transient_pull_error,
};

use declared::has_address;
pub(crate) use declared::{check_job_ready, daemonset_pending_restart};
pub(crate) use deletion::wait_gone;
pub(crate) use imports::{wait_for_expectations, wait_for_import_target};
pub(crate) use terminal::termination_output;

#[cfg(test)]
use declared::{
    DECLARED_FAILURE_GRACE, DeclaredFailure, FailedRule, GenerationField, PendingRestartRule,
    PendingState, ReadyRule, declared_readiness, unserved_crd_versions,
};
#[cfg(test)]
use imports::{check_secret_keys, expectations, split_api_version};
#[cfg(test)]
use terminal::{
    TERMINATION_OUTPUT_LINES, current_daemonset_revision_hash, current_replicaset,
    rollout_observed, workload_label_selector,
};

use declared::{
    FailureWatch, declared_failure, declared_pending_restart, is_wait_for_first_consumer,
    pods_awaiting_availability, readiness_message,
};
use terminal::{Restarts, pod_ready, progress_fingerprint, scan_terminal};

/// Return whether API discovery serves the kind that `crd` defines.
///
/// The apiserver can report a CRD `Established=True` a moment before its
/// discovery endpoint lists the new kind, and longer behind an HA load
/// balancer. A dependent applied in that window fails with "no matches for
/// kind", so a CRD counts as ready only once discovery serves its kind. The
/// query reads the aggregated document of the CRD's group
/// ([`discovery::discover_groups`]). A CRD without a group or kind is left
/// to the apiserver to refuse.
pub(super) async fn crd_kind_served(client: &Client, crd: &Value) -> bool {
    let (Some(group), Some(kind)) = (
        crd.pointer("/spec/group").and_then(Value::as_str),
        crd.pointer("/spec/names/kind").and_then(Value::as_str),
    ) else {
        return true;
    };
    match discovery::discover_groups(client, &[group]).await {
        Ok(found) => discovery::find(&found, group, kind).is_some(),
        Err(e) => {
            tracing::debug!(group, kind, error = %e, "CRD group discovery failed, retrying");
            false
        }
    }
}

/// The status a CRD reports while it waits for discovery to serve its kind.
pub(super) const CRD_AWAITING_DISCOVERY: &str =
    "CRD is Established, but the API server does not serve its kind yet";

/// Default timeout for readiness polling.
pub const DEFAULT_TIMEOUT: Duration = Duration::from_secs(180);

/// Default interval between readiness polls.
pub(super) const POLL_INTERVAL: Duration = Duration::from_secs(2);

/// Errors from readiness polling.
#[derive(Error, Debug)]
pub(crate) enum ReadinessError {
    #[error("failed to fetch resource for readiness check: {0}")]
    FetchError(#[source] kube::Error),
    #[error("malformed import target: {0}")]
    MalformedImportTarget(String),
}

/// Result of a readiness check.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ReadinessResult {
    /// Resource is ready.
    Ready,
    /// The resource is ready, and its running workload keeps the previous
    /// spec until someone restarts it, so the deploy reports this instead of
    /// waiting. `message` says why. For an `OnDelete` DaemonSet, `stale` is
    /// how many of its pods run the previous template. A custom resource
    /// whose declared `pendingRestart` state matches has no count.
    ReadyPendingRestart { stale: Option<i64>, message: String },
    /// Timed out waiting for readiness.
    TimedOut { elapsed: Duration, message: String },
    /// The poll loop observed a cancellation request and bailed before
    /// reaching a definitive state. Caller should propagate cancellation
    /// rather than treating this as a failure.
    Cancelled,
    /// Resource entered a terminal failure state. `output` holds the last
    /// lines a failed container wrote (see [`termination_output`]); empty
    /// when nothing was recorded.
    Failed {
        message: String,
        output: Vec<String>,
    },
    /// An import target exists on the cluster but does not match the shape
    /// declared by its marker. Currently only produced by `Secret` imports
    /// when one or more `expected_keys` are missing from `data`.
    ImportMismatch {
        missing_keys: Vec<String>,
        message: String,
    },
}

/// Return the readiness failure for `rid`, which is being deleted for
/// `reason` ([`deletion_reason`]).
pub(crate) fn being_deleted(rid: &ResourceId, reason: &str) -> String {
    format!(
        "{rid} is {reason}, so it cannot become ready. Run `kix deploy` again once {rid} is gone.",
        rid = rid.display_id()
    )
}

/// The id of the change record that made a `LoadBalancer` Service wait for
/// its address. A timeout on such a Service starts with it.
const LOAD_BALANCER_WAIT_ID: &str = "[K1243] ";

/// Return what to do about a `LoadBalancer` Service that got no address. A
/// Service that sets `spec.loadBalancerClass` is served only by a controller
/// for that class, and the cluster's default load balancer ignores it. A
/// Service without a class waits for the default load balancer.
fn load_balancer_advice(service: &DynamicObject) -> String {
    let namespace = service.metadata.namespace.as_deref().unwrap_or("default");
    let name = service.metadata.name.as_deref().unwrap_or("unknown");
    let describe = format!("kubectl describe service -n {namespace} {name}");
    match service
        .data
        .pointer("/spec/loadBalancerClass")
        .and_then(Value::as_str)
    {
        Some(class) => format!(
            "Kix stopped waiting for an address. Because spec.loadBalancerClass is \"{class}\", \
             the cluster's default load balancer ignores this Service. Check that a load balancer \
             controller for \"{class}\" is running on the cluster, or remove spec.loadBalancerClass \
             to use the default load balancer. Run `{describe}` to inspect the Service's events."
        ),
        None => format!(
            "Kix stopped waiting for an address. Run `{describe}` to inspect the Service's events. \
             If this cluster has no load balancer, change the Service's type to \
             ClusterIP or NodePort, and set cluster.roles.loadBalancer.binding = \"absent\" \
             in the cluster definition so the build rejects LoadBalancer Services."
        ),
    }
}

/// Return what to do about an Ingress that got no address. The controller
/// that creates the load balancer reports a failure as an event on the
/// Ingress and in its log, and leaves the status empty.
fn ingress_advice(ingress: &DynamicObject) -> String {
    let namespace = ingress.metadata.namespace.as_deref().unwrap_or("default");
    let name = ingress.metadata.name.as_deref().unwrap_or("unknown");
    let class = ingress
        .data
        .pointer("/spec/ingressClassName")
        .and_then(Value::as_str);
    let controller = match class {
        Some(class) => format!("the load balancer controller for ingress class \"{class}\""),
        None => "the load balancer controller".to_string(),
    };
    format!(
        "The ingress controller has published no address for Ingress {namespace}/{name}. Run \
         `kubectl describe ingress -n {namespace} {name}` to see why in the Ingress's events. \
         If the events give no reason, check that {controller} is running and read its log."
    )
}

/// What this deploy changed that a readiness wait judges the live object
/// against.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Changes {
    /// When this deploy changed the object, or `None` when it left the
    /// object as it was.
    pub applied_at: Option<DateTime<Utc>>,
    /// The objects this deploy changed that the object depends on, directly
    /// or through objects it left as they were, sorted by kind, namespace,
    /// and name. When it lists any, a crash loop waits for its restart
    /// ([`wait_for_ready`]).
    pub changed: Vec<ResourceId>,
}

/// The longest the kubelet waits before it restarts a crashed container.
/// This is the kubelet's `MaxContainerBackOff`, the cap on the crash-loop
/// back-off, which doubles from 10 seconds after each crash.
const MAX_CONTAINER_BACKOFF: Duration = Duration::from_secs(5 * 60);

/// How many containers a timeout note names before it counts the rest.
const AWAITING_NAMED: usize = 3;

/// Return the sentences a timeout adds when `containers` (as `(pod,
/// container)`) of workload `rid` in `namespace` have kept the restart count
/// the wait noted `since` ago. It names at most [`AWAITING_NAMED`]
/// containers and their pods.
fn awaiting_restart_note(
    rid: &ResourceId,
    namespace: &str,
    containers: &[(String, String)],
    since: Duration,
) -> String {
    let named = &containers[..containers.len().min(AWAITING_NAMED)];
    let mut items: Vec<String> = named
        .iter()
        .map(|(pod, container)| {
            format!(
                "container {} of pod {}",
                printable(container),
                printable(pod)
            )
        })
        .collect();
    let others = containers.len() - named.len();
    match others {
        0 => {}
        1 => items.push("1 other container".to_string()),
        n => items.push(format!("{n} other containers")),
    }
    let items = match items.as_slice() {
        [] => return String::new(),
        [one] => one.clone(),
        [a, b] => format!("{a} or {b}"),
        [rest @ .., last] => format!("{}, or {last}", rest.join(", ")),
    };
    let mut note = format!(
        "Kubernetes has not restarted {items} in the last {}s.",
        since.as_secs()
    );
    // Deleting a Job's pod can count against its `backoffLimit`, and the
    // scheduler gives a Job its own next step.
    if rid.group_kind() != kinds::JOB {
        let mut pods: Vec<&str> = named.iter().map(|(pod, _)| pod.as_str()).collect();
        pods.dedup();
        let (the_pod, one) = if pods.len() == 1 {
            ("the pod", "a new one")
        } else {
            ("the pods", "new ones")
        };
        let lead = if others == 0 {
            format!("Deleting {the_pod} starts {one} at once:")
        } else {
            format!("Deleting {the_pod} starts {one} at once, for example:")
        };
        note.push_str(&format!(
            " {lead} `kubectl delete pod -n {} {}`.",
            printable(namespace),
            printable(&pods.join(" "))
        ));
    }
    note
}

/// The total time a wait for one object may always take, however short its
/// idle budget is ([`total_limit`]).
const MIN_TOTAL_LIMIT: Duration = Duration::from_secs(5 * 60);

/// Return how long a wait for one object may take in total when it may go
/// `idle_budget` without progress. The limit ends the wait for an object that
/// keeps changing and never gets there. It is never shorter than the idle
/// budget, so a longer `--timeout` always gives an object more time.
fn total_limit(idle_budget: Duration) -> Duration {
    idle_budget.max(MIN_TOTAL_LIMIT)
}

/// Return `spec.minReadySeconds` of a Deployment, StatefulSet, or DaemonSet,
/// or zero for another kind.
fn min_ready_duration(obj: &DynamicObject, kind: kinds::GroupKind<'_>) -> Duration {
    if !matches!(
        kind,
        kinds::DEPLOYMENT | kinds::STATEFUL_SET | kinds::DAEMON_SET
    ) {
        return Duration::ZERO;
    }
    let seconds = obj
        .data
        .pointer("/spec/minReadySeconds")
        .and_then(Value::as_u64)
        .unwrap_or(0);
    Duration::from_secs(seconds)
}

/// When the wait first saw each ready pod of a workload's current revision,
/// by pod name.
#[derive(Debug, Default)]
struct ReadySince(std::collections::HashMap<String, Instant>);

impl ReadySince {
    /// Note the ready pods among `pods` at `now`. Forget a pod that is no
    /// longer ready, because its `minReadySeconds` starts again once it is
    /// ready again.
    fn observe(&mut self, pods: &[Value], now: Instant) {
        let ready: std::collections::HashSet<&str> = pods
            .iter()
            .filter(|p| pod_ready(p))
            .filter_map(|p| p.pointer("/metadata/name").and_then(Value::as_str))
            .collect();
        self.0.retain(|name, _| ready.contains(name.as_str()));
        for name in ready {
            self.0.entry(name.to_string()).or_insert(now);
        }
    }

    /// Return when the last ready pod is due to become available. A pod
    /// became ready no later than when the wait first saw it ready, so
    /// Kubernetes counts it as available by that time plus `min_ready`.
    fn available_due(&self, min_ready: Duration) -> Option<Instant> {
        self.0.values().max().map(|seen| *seen + min_ready)
    }
}

/// Wait for a resource to become ready, polling every 2 seconds.
///
/// Uses a two-tier timeout model:
///
/// * **Idle progress timeout** (`timeout` argument): the maximum time to wait
///   without observing any progress in the resource's status. The progress
///   fingerprint combines the readiness message, the status without its times,
///   and pod-level state (phases, restart counts, and waiting reasons). Whenever
///   the fingerprint changes between polls, this timer resets so a slow but
///   actively rolling Deployment does not time out.
/// * **Total limit** ([`total_limit`], 5 minutes, or `timeout` when that is
///   longer): an upper bound enforced regardless of progress, catching
///   resources whose fingerprint changes continuously without reaching Ready.
///   The wait extends it once for a pending crash-loop restart, as described
///   below.
///
/// A Deployment, StatefulSet, or DaemonSet that sets `spec.minReadySeconds`
/// counts its pods as available only once they have stayed ready that long,
/// and its status does not change while they wait. While some of its pods are
/// ready but not yet available, the idle timeout starts only once the last
/// pod the wait saw become ready is due to become available
/// ([`ReadySince`]). The total limit rises by `minReadySeconds`.
///
/// An object being deleted fails at once ([`deletion_reason`]): it will be
/// gone soon, so it never becomes ready.
///
/// Before each poll iteration, scans for terminal failure signals
/// (`ImagePullBackOff`, `CrashLoopBackOff` past threshold,
/// `ProgressDeadlineExceeded`, or Job backoff exhausted) and returns `Failed`
/// immediately on a match. An image pull that failed for a network reason is
/// not terminal because the kubelet pulls again. A timeout during such a
/// retry ends its message with the pull error.
///
/// When this deploy changed something the object depends on
/// (`changes.changed`), the change may have fixed the cause of a crash
/// loop. The wait then notes the restart count of each container, and a
/// passed progress deadline, when it first reads them ([`Restarts`]). A
/// crash loop whose count has not moved has not run since the wait noted
/// it, so it waits for its restart: the wait allows [`MAX_CONTAINER_BACKOFF`]
/// from when it first sees one, the idle budget starts only after that time,
/// and the total limit rises once to that time plus the idle budget. A
/// crash after the count moved fails at once. A progress deadline that had
/// already passed when the wait noted it does not count, and one that
/// passes during the wait counts as usual. Image pull and container
/// configuration errors and a failed Job count as usual.
///
/// A custom resource whose `kix.run/readiness` annotation lists `failed`
/// states ends the same way when the controller reports one of them for the
/// current spec ([`declared_failure`]). A match counts as current when its
/// `observedGeneration` has reached `metadata.generation`, or its
/// condition's `lastTransitionTime` is later than `changes.applied_at`, the
/// time this deploy changed the object (`None` when it left the object
/// unchanged); with neither field, the state must hold for
/// [`DECLARED_FAILURE_GRACE`] first.
///
/// A ready custom resource whose declared `pendingRestart` state matches for
/// the current spec returns `ReadyPendingRestart`, as an `OnDelete` DaemonSet
/// with pods on the previous template does ([`declared_pending_restart`]).
///
/// While a Deployment, StatefulSet, or DaemonSet is not ready, the message
/// comes from [`rollout_not_ready_reason`], as `kix status` does: the ready
/// pods of the current revision, why the first one that is not ready waits,
/// and the pods that hold back a StatefulSet's update.
///
/// Returns `Ready` on success, `Failed` on a terminal signal, `TimedOut` when
/// either timeout budget elapses, or `Cancelled` if `cancel` is triggered.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn wait_for_ready(
    client: &Client,
    ar: &ApiResource,
    scope: &Scope,
    rid: &ResourceId,
    changes: Changes,
    timeout: Duration,
    cancel: &CancelToken,
    on_status: impl Fn(&str),
) -> Result<ReadinessResult, ReadinessError> {
    let (name, kind) = (rid.name.as_str(), rid.group_kind());
    let applied_at = changes.applied_at;
    // Only the live object says whether an Ingress has a rule, so the wait
    // reads every Ingress.
    if is_immediate_kind(kind, true) {
        return Ok(ReadinessResult::Ready);
    }

    let api: Api<DynamicObject> = discovery::api_for(client, ar, scope, rid);

    let idle_budget = timeout;
    let mut total_limit = total_limit(idle_budget);
    // When the restart of the first crash loop the wait saw is due at the
    // latest. It is set once, so the wait extends its budgets only once.
    let mut restart_due: Option<Instant> = None;
    let mut restarts = (!changes.changed.is_empty()).then(Restarts::default);
    // When the wait noted the restart counts.
    let mut noted_at: Option<Instant> = None;

    let start = Instant::now();
    let mut last_progress_at = start;
    let mut last_fingerprint = String::new();
    let mut failure_watch = FailureWatch::default();
    let mut ready_since = ReadySince::default();

    loop {
        if cancel.is_cancelled() {
            return Ok(ReadinessResult::Cancelled);
        }
        let obj = match api.get(name).await {
            Ok(obj) => obj,
            Err(e) => return Err(ReadinessError::FetchError(e)),
        };
        if let Some(reason) = deletion_reason(&obj) {
            return Ok(ReadinessResult::Failed {
                message: being_deleted(rid, &reason),
                output: Vec::new(),
            });
        }

        // PVCs with WaitForFirstConsumer storage classes stay Pending until a pod
        // mounts them. Treat these as ready so downstream pods can be created,
        // which will then trigger the actual binding.
        if kind == kinds::PERSISTENT_VOLUME_CLAIM {
            let phase = obj
                .data
                .pointer("/status/phase")
                .and_then(Value::as_str)
                .unwrap_or("");
            if phase == "Pending"
                && let Some(sc_name) = obj
                    .data
                    .pointer("/spec/storageClassName")
                    .and_then(Value::as_str)
                && is_wait_for_first_consumer(client, sc_name).await
            {
                return Ok(ReadinessResult::Ready);
            }
        }

        // Check terminal failures before readiness so partial success does not
        // hide a Failed condition.
        let ns_for_pods = obj.metadata.namespace.as_deref().unwrap_or_default();
        let scan = scan_terminal(client, &obj, kind, ns_for_pods, restarts.as_mut()).await;
        if noted_at.is_none() && restarts.as_ref().is_some_and(Restarts::is_noted) {
            noted_at = Some(Instant::now());
        }
        if let Some((reason, detail)) = scan.terminal {
            return Ok(ReadinessResult::Failed {
                message: format!("{}: {detail}", reason.as_str()),
                output: termination_output(&scan.pods),
            });
        }
        if !scan.awaiting_restart.is_empty() && restart_due.is_none() {
            let due = Instant::now() + MAX_CONTAINER_BACKOFF;
            total_limit = total_limit.max(due.duration_since(start) + idle_budget);
            restart_due = Some(due);
        }

        if let Some(message) =
            failure_watch.observe(declared_failure(&obj, kind, applied_at), Instant::now())
        {
            return Ok(ReadinessResult::Failed {
                message,
                output: Vec::new(),
            });
        }

        let mut message = match &scan.rollout {
            Some(pods) => format!(
                "{}/{name}: {}",
                kind.kind,
                rollout_not_ready_reason(&obj, kind, Some(pods))
            ),
            None => readiness_message(&obj, kind),
        };
        if check_readiness(&obj, kind) {
            if kind == kinds::DAEMON_SET
                && let Some(stale) = daemonset_pending_restart(&obj.data)
            {
                let pods = if stale == 1 {
                    "pod still runs"
                } else {
                    "pods still run"
                };
                return Ok(ReadinessResult::ReadyPendingRestart {
                    stale: Some(stale),
                    message: format!(
                        "{stale} {pods} the previous pod template, and the DaemonSet replaces a pod only when someone deletes it"
                    ),
                });
            }
            if let Some(message) = declared_pending_restart(&obj, applied_at) {
                return Ok(ReadinessResult::ReadyPendingRestart {
                    stale: None,
                    message,
                });
            }
            if kind != kinds::CUSTOM_RESOURCE_DEFINITION || crd_kind_served(client, &obj.data).await
            {
                return Ok(ReadinessResult::Ready);
            }
            message = CRD_AWAITING_DISCOVERY.to_string();
        }

        let min_ready = min_ready_duration(&obj, kind);
        // A rollout that waits out `minReadySeconds` once still fits under
        // the limit, also after a crash-loop restart raised it.
        let limit = total_limit + min_ready;
        if let Some(pods) = &scan.rollout {
            ready_since.observe(&pods.current, Instant::now());
        }

        // Compute progress fingerprint and reset the idle timer on any change.
        let fingerprint = progress_fingerprint(&obj, kind, &scan.pods);
        if fingerprint != last_fingerprint {
            last_fingerprint = fingerprint;
            last_progress_at = Instant::now();
        }

        // Neither a pod that is ready and waiting out `minReadySeconds` nor a
        // container waiting for its restart is idle, so the idle budget starts
        // once the later of the two is due.
        let now = Instant::now();
        let mut progress_at = last_progress_at;
        let mut waited_for_restart = false;
        if !min_ready.is_zero()
            && pods_awaiting_availability(&obj.data, kind) > 0
            && let Some(due) = ready_since.available_due(min_ready)
        {
            progress_at = progress_at.max(due);
        }
        if let Some(due) = restart_due
            && !scan.awaiting_restart.is_empty()
            && due > progress_at
        {
            progress_at = due;
            waited_for_restart = true;
        }
        let idle = now.saturating_duration_since(progress_at);
        let total = now.duration_since(start);
        if scan.pull_retrying.is_some() {
            message.push_str(", retrying an image pull");
        }
        let waiting = if scan.awaiting_restart.is_empty() {
            ""
        } else {
            ", waiting for Kubernetes to restart a crashed container"
        };
        on_status(&format!("{message}{waiting} (idle {}s)", idle.as_secs()));
        if let Some(pull) = &scan.pull_retrying {
            message = format!("{message} after this error: {pull}");
        }

        let out_of_time = idle >= idle_budget || total >= limit;
        let mut lead = "";
        if out_of_time && kind == kinds::SERVICE {
            lead = LOAD_BALANCER_WAIT_ID;
            message = format!("{message}. {}", load_balancer_advice(&obj));
        }
        if out_of_time && kind == kinds::INGRESS && !has_address(&obj.data) {
            message = format!("{message}. {}", ingress_advice(&obj));
        }
        if out_of_time && !scan.awaiting_restart.is_empty() {
            let since = noted_at.map_or(Duration::ZERO, |at| now.saturating_duration_since(at));
            let note = awaiting_restart_note(rid, ns_for_pods, &scan.awaiting_restart, since);
            message = format!("{message}. {note}");
        }
        if idle >= idle_budget {
            let budget = idle_budget.as_secs();
            let stalled = now.saturating_duration_since(last_progress_at).as_secs();
            let message = if waited_for_restart {
                format!(
                    "{lead}no readiness progress for {stalled}s (timeout {budget}s, after a 5-minute wait for the container to restart): {message}"
                )
            } else if progress_at > last_progress_at {
                format!(
                    "{lead}no readiness progress for {stalled}s (timeout {budget}s, after the pods had been ready for minReadySeconds, {}s): {message}. The pods have been ready for longer than minReadySeconds, but {}/{name} still does not count them as available",
                    min_ready.as_secs(),
                    kind.kind
                )
            } else {
                format!("{lead}no readiness progress for {stalled}s (timeout {budget}s): {message}")
            };
            return Ok(ReadinessResult::TimedOut {
                elapsed: total,
                message,
            });
        }
        if total >= limit {
            return Ok(ReadinessResult::TimedOut {
                elapsed: total,
                message: format!(
                    "{lead}still not ready after {}s in total: {message}",
                    limit.as_secs()
                ),
            });
        }

        tokio::time::sleep(POLL_INTERVAL).await;
    }
}
