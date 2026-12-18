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
mod snapshot;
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
use crate::manifest::kinds::{self, GroupKind};
use crate::manifest::types::ResourceId;

pub(crate) use declared::served_crd_versions;
pub use declared::{
    check_readiness, declared_rule, is_immediate, is_immediate_kind, not_ready_reason,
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
    readiness_message,
};
pub(crate) use snapshot::{Snapshot, take_snapshot};
use terminal::{StaleFailure, progress_fingerprint, scan_terminal};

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

/// What this deploy changed that a readiness wait judges the live object
/// against.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Changes {
    /// When this deploy changed the object, or `None` when it left the
    /// object as it was.
    pub applied_at: Option<DateTime<Utc>>,
    /// The workload as it was before this deploy changed something it
    /// depends on, directly or through other objects, or `None` when this
    /// deploy changed nothing it depends on ([`take_snapshot`]).
    pub before: Option<Snapshot>,
}

/// The longest the kubelet waits before it restarts a crashed container.
/// This is the kubelet's `MaxContainerBackOff`, the cap on the crash-loop
/// back-off, which doubles from 10 seconds after each crash.
const MAX_CONTAINER_BACKOFF: Duration = Duration::from_secs(5 * 60);

/// Return what to do about a workload whose pods failed before this deploy
/// changed something the workload depends on, once the wait for them ran
/// out. Deleting a Job's pod can count against the Job's `backoffLimit`, so
/// for a Job the advice is to wait.
fn stale_failure_advice(kind: GroupKind<'_>, namespace: &str, stale: &[StaleFailure]) -> String {
    let mut pods: Vec<&str> = Vec::new();
    for failure in stale {
        if !pods.contains(&failure.pod.as_str()) {
            pods.push(&failure.pod);
        }
    }
    // Each stale failure is a different container.
    let containers = match stale {
        [_] => "container",
        _ => "containers",
    };
    let workload = if kind == kinds::JOB {
        "Job"
    } else {
        "workload"
    };
    let (subject, them, the_pods) = match pods.as_slice() {
        [pod] => (format!("Pod {pod}"), "it", "the pod"),
        _ => (format!("Pods {}", pods.join(", ")), "them", "the pods"),
    };
    let retry = if stale.iter().all(|f| f.reason == TerminalReason::CrashLoop) {
        "Kubernetes waits up to 5 minutes before it restarts a crashed container.".to_string()
    } else {
        format!("Kubernetes keeps trying to start the {containers}.")
    };
    let next = if kind == kinds::JOB {
        format!("Wait for the {containers} to restart, then deploy again.")
    } else {
        format!(
            "Wait for the {containers} to restart and deploy again, or run \
             `kubectl delete pod -n {namespace} {}` to replace {the_pods} now.",
            pods.join(" ")
        )
    };
    format!(
        "{subject} failed before this deploy changed something the {workload} depends on, \
         so Kix waited for {them} to run again. {retry} {next}"
    )
}

/// The note a timeout gets when the Deployment had passed its progress
/// deadline before this deploy changed something it depends on.
const STALE_DEADLINE_NOTE: &str = "The Deployment passed its progress deadline before this \
     deploy changed something it depends on, so Kix waited for the rollout to progress again.";

/// Upper bound on how long any single resource may take to become Ready.
/// Enforced regardless of the per-resource idle budget so a resource whose
/// fingerprint changes continuously without reaching Ready still times out.
/// A wait extends it once for a crash-loop restart that a change upstream
/// may have fixed ([`wait_for_ready`]).
const HARD_CEILING: Duration = Duration::from_secs(5 * 60);

/// Wait for a resource to become ready, polling every 2 seconds.
///
/// Uses a two-tier timeout model:
///
/// * **Idle progress timeout** (`timeout` argument): the maximum time to wait
///   without observing any progress in the resource's status. The progress
///   fingerprint combines the readiness message, `observedGeneration`, and
///   pod-level state (phases, restart counts, and waiting reasons). Whenever
///   the fingerprint changes between polls, this timer resets so a slow but
///   actively rolling Deployment does not time out.
/// * **Hard ceiling** ([`HARD_CEILING`], 5 minutes): an upper bound
///   enforced regardless of progress, catching resources whose fingerprint
///   changes continuously without reaching Ready. The wait extends it once
///   for a pending crash-loop restart, as described below.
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
/// When this deploy changed something the object depends on, the change may
/// have fixed the cause of a failure the object reported before.
/// `changes.before` then holds a [`Snapshot`] of the workload from before
/// that change, and a failure Kubernetes retries counts only when the
/// snapshot shows it happened later. When the wait first sees such a crash
/// waiting for its restart, it allows [`MAX_CONTAINER_BACKOFF`] from then for
/// the restart. While a crash waits, the idle budget starts only after that
/// time, and the hard ceiling rises once to that time plus the idle budget.
/// A timeout says that the failure came before the change and what to do. A
/// failed Job always counts.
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
    if is_immediate_kind(kind) {
        return Ok(ReadinessResult::Ready);
    }

    let api: Api<DynamicObject> = discovery::api_for(client, ar, scope, rid);

    let idle_budget = timeout;
    let mut hard_ceiling = HARD_CEILING;
    // When the restart of a crash from before the change is due at the
    // latest. It is set once, so the wait extends its budgets only once.
    let mut restart_due: Option<Instant> = None;

    let start = Instant::now();
    let mut last_progress_at = start;
    let mut last_fingerprint = String::new();
    let mut failure_watch = FailureWatch::default();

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
        let scan = scan_terminal(client, &obj, kind, ns_for_pods, changes.before.as_ref()).await;
        if let Some((reason, detail)) = scan.terminal {
            return Ok(ReadinessResult::Failed {
                message: format!("{}: {detail}", reason.as_str()),
                output: termination_output(&scan.pods),
            });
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

        // Compute progress fingerprint and reset the idle timer on any change.
        let fingerprint = progress_fingerprint(&obj, kind, &scan.pods);
        if fingerprint != last_fingerprint {
            last_fingerprint = fingerprint;
            last_progress_at = Instant::now();
        }

        // A container waiting for its restart is not idle, so the idle
        // budget starts once the restart is due.
        let now = Instant::now();
        let mut progress_at = last_progress_at;
        if scan
            .stale
            .iter()
            .any(|f| f.reason == TerminalReason::CrashLoop)
        {
            let due = match restart_due {
                Some(due) => due,
                None => {
                    let due = now + MAX_CONTAINER_BACKOFF;
                    hard_ceiling = hard_ceiling.max(due.duration_since(start) + idle_budget);
                    *restart_due.insert(due)
                }
            };
            progress_at = progress_at.max(due);
        }
        let idle = now.saturating_duration_since(progress_at);
        let total = now.duration_since(start);
        if scan.pull_retrying.is_some() {
            message.push_str(", retrying an image pull");
        }
        on_status(&format!("{message} (idle {}s)", idle.as_secs()));
        if let Some(pull) = &scan.pull_retrying {
            message = format!("{message} after this error: {pull}");
        }

        let out_of_time = idle >= idle_budget || total >= hard_ceiling;
        let mut lead = "";
        if out_of_time && kind == kinds::SERVICE {
            lead = LOAD_BALANCER_WAIT_ID;
            message = format!("{message}. {}", load_balancer_advice(&obj));
        }
        if out_of_time && !scan.stale.is_empty() {
            let advice = stale_failure_advice(kind, ns_for_pods, &scan.stale);
            message = format!("{message}. {advice}");
        }
        if out_of_time && scan.stale_deadline.is_some() {
            message = format!("{message}. {STALE_DEADLINE_NOTE}");
        }
        if idle >= idle_budget {
            let budget = if progress_at > last_progress_at {
                format!(
                    "timeout {}s, counted from when the crashed container was due to restart",
                    idle_budget.as_secs()
                )
            } else {
                format!("timeout {}s", idle_budget.as_secs())
            };
            return Ok(ReadinessResult::TimedOut {
                elapsed: total,
                message: format!(
                    "{lead}no readiness progress for {}s ({budget}): {message}",
                    now.saturating_duration_since(last_progress_at).as_secs()
                ),
            });
        }
        if total >= hard_ceiling {
            return Ok(ReadinessResult::TimedOut {
                elapsed: total,
                message: format!(
                    "{lead}hard ceiling {}s exceeded: {message}",
                    hard_ceiling.as_secs()
                ),
            });
        }

        tokio::time::sleep(POLL_INTERVAL).await;
    }
}
