//! Terminal workload failure classification and progress fingerprinting.

use std::collections::{HashMap, HashSet};

use kube::{
    api::{Api, DynamicObject},
    client::Client,
    discovery::ApiResource,
};
use serde_json::Value;

use super::declared::readiness_message;
use super::identity::{classify_pod_identity, identity_env};
use crate::manifest::kinds::{self, GroupKind};

/// Number of container restarts required before CrashLoopBackOff is treated
/// as terminal. Allows a couple of flapping-startup cycles (InitContainer
/// ordering, DB migrations waiting for a sidecar, etc.) before we give up.
const CRASHLOOP_RESTART_THRESHOLD: i64 = 3;

/// Classification of a terminal workload failure. Bubbles up from the per-pod
/// and per-workload classifiers ([`classify_pod_terminal`], [`classify_workload_terminal`]) so callers
/// can render the machine-readable reason distinctly from the free-form message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TerminalReason {
    /// Container image pull failed (ImagePullBackOff, ErrImagePull, InvalidImageName).
    ImagePull,
    /// Container config invalid (CreateContainerConfigError, CreateContainerError).
    ContainerConfig,
    /// CrashLoopBackOff past the restart threshold.
    CrashLoop,
    /// Deployment rollout exceeded spec.progressDeadlineSeconds.
    ProgressDeadline,
    /// Job exceeded spec.backoffLimit.
    JobBackoffExceeded,
    /// A pod of the current revision lacks the environment variables that
    /// the platform adds when it gives the pod its cloud identity.
    CloudIdentityNotApplied,
}

impl TerminalReason {
    pub fn as_str(&self) -> &'static str {
        match self {
            TerminalReason::ImagePull => "ImagePullBackOff",
            TerminalReason::ContainerConfig => "CreateContainerConfigError",
            TerminalReason::CrashLoop => "CrashLoopBackOff",
            TerminalReason::ProgressDeadline => "ProgressDeadlineExceeded",
            TerminalReason::JobBackoffExceeded => "JobBackoffExceeded",
            TerminalReason::CloudIdentityNotApplied => "CloudIdentityNotApplied",
        }
    }
}

/// Scan a single pod's containerStatuses for a terminal failure reason.
/// Returns the first terminal signal found and a human-readable message.
///
/// Kept pure and test-driven so the noisy-event classification logic is
/// independent of the cluster poll loop.
pub fn classify_pod_terminal(pod: &Value) -> Option<(TerminalReason, String)> {
    pod_evidence(pod, None).terminal
}

/// The restart count of each container of a workload's pods, and the
/// workload's passed progress deadline, when a readiness wait first read
/// them.
///
/// A wait keeps one when this deploy changed something the workload depends
/// on. The change may have fixed the cause of a crash loop. A crash loop
/// whose count has not moved since the wait noted it has not run since then,
/// so it waits for Kubernetes to restart it and does not end the wait. A
/// progress deadline that had already passed when the wait noted it does not
/// end the wait either. A pod or container that the wait had not seen yet,
/// and a deadline that passes during the wait, count as usual.
#[derive(Debug, Default)]
pub(super) struct Restarts {
    noted: bool,
    /// The count of each container, by [`container_key`].
    counts: HashMap<(String, bool, String), i64>,
    /// The containers that the wait has seen waiting for their restart.
    awaited: HashSet<(String, bool, String)>,
    /// The `lastTransitionTime` of the passed progress deadline at the first
    /// read, or `Some(None)` when none had passed.
    deadline: Option<Option<String>>,
}

impl Restarts {
    /// Note the count of every container of `pods`. Only the first call
    /// notes anything, so pods that appear later count as new.
    pub(super) fn note(&mut self, pods: &[Value]) {
        if self.noted {
            return;
        }
        self.noted = true;
        for pod in pods {
            for (init, cs) in statuses(pod) {
                if let Some(key) = container_key(pod, init, cs) {
                    self.counts.insert(key, restart_count(cs));
                }
            }
        }
    }

    pub(super) fn is_noted(&self) -> bool {
        self.noted
    }

    /// Return whether the progress deadline `passed_at` (its condition's
    /// `lastTransitionTime`) had already passed when the wait first read the
    /// workload. The first call notes the deadline.
    pub(super) fn deadline_is_noted(&mut self, passed_at: Option<&str>) -> bool {
        let noted = self
            .deadline
            .get_or_insert_with(|| passed_at.map(str::to_owned));
        passed_at.is_some() && noted.as_deref() == passed_at
    }
}

fn container_key(pod: &Value, init: bool, cs: &Value) -> Option<(String, bool, String)> {
    let uid = pod.pointer("/metadata/uid").and_then(Value::as_str)?;
    let name = cs.get("name").and_then(Value::as_str)?;
    Some((uid.to_string(), init, name.to_string()))
}

fn statuses(pod: &Value) -> impl Iterator<Item = (bool, &Value)> {
    // Check both init and regular container statuses. InitContainer failures
    // are common for things like "wait-for-db" containers with a bad image.
    [
        ("/status/initContainerStatuses", true),
        ("/status/containerStatuses", false),
    ]
    .into_iter()
    .filter_map(|(slot, init)| {
        pod.pointer(slot)
            .and_then(Value::as_array)
            .map(|statuses| statuses.iter().map(move |cs| (init, cs)))
    })
    .flatten()
}

/// What the container statuses of one or more pods say about a terminal
/// failure.
#[derive(Debug, Default)]
pub(super) struct PodEvidence {
    /// The first failure that counts, which ends the wait.
    pub terminal: Option<(TerminalReason, String)>,
    /// The crash loops whose restart count has not moved since [`Restarts`]
    /// noted it, as `(pod, container)`.
    pub awaiting_restart: Vec<(String, String)>,
}

/// Return the first failure of `pod`'s containers that counts, and the
/// crash loops waiting for a restart.
///
/// Without `restarts` every failure counts. With them, a crash loop whose
/// count equals the noted count waits for its restart, and `restarts`
/// records that the wait saw it waiting. A crash after the count moved
/// counts at once, and its message says that Kubernetes restarted the
/// container during this deploy when the wait saw it waiting. An image pull
/// or container configuration error always counts.
pub(super) fn pod_evidence(pod: &Value, mut restarts: Option<&mut Restarts>) -> PodEvidence {
    let pod_name = pod
        .pointer("/metadata/name")
        .and_then(Value::as_str)
        .unwrap_or("?");
    let mut evidence = PodEvidence::default();
    for (init, cs) in statuses(pod) {
        let Some((reason, mut message)) = container_failure(pod_name, cs) else {
            continue;
        };
        let key = container_key(pod, init, cs);
        let restarts = match (&reason, restarts.as_deref_mut(), key) {
            (TerminalReason::CrashLoop, Some(restarts), Some(key)) => Some((restarts, key)),
            _ => None,
        };
        if let Some((restarts, key)) = restarts {
            if restarts.counts.get(&key) == Some(&restart_count(cs)) {
                let container = cs.get("name").and_then(Value::as_str).unwrap_or("?");
                evidence
                    .awaiting_restart
                    .push((pod_name.to_string(), container.to_string()));
                restarts.awaited.insert(key);
                continue;
            }
            if restarts.awaited.contains(&key) {
                message.push_str(
                    ". Kubernetes restarted the container during this deploy, and it crashed again",
                );
            }
        }
        evidence.terminal = Some((reason, message));
        return evidence;
    }
    evidence
}

/// Return the evidence of the first pod in `pods` with a failure that
/// counts, or else every crash loop waiting for a restart.
pub(super) fn pods_evidence(pods: &[Value], mut restarts: Option<&mut Restarts>) -> PodEvidence {
    let mut awaiting_restart = Vec::new();
    for pod in pods {
        let evidence = pod_evidence(pod, restarts.as_deref_mut());
        if evidence.terminal.is_some() {
            return evidence;
        }
        awaiting_restart.extend(evidence.awaiting_restart);
    }
    PodEvidence {
        terminal: None,
        awaiting_restart,
    }
}

fn restart_count(cs: &Value) -> i64 {
    cs.get("restartCount").and_then(Value::as_i64).unwrap_or(0)
}

/// Return the terminal failure one container status reports and its
/// message.
fn container_failure(pod_name: &str, cs: &Value) -> Option<(TerminalReason, String)> {
    let container = cs.get("name").and_then(Value::as_str).unwrap_or("?");
    let waiting_reason = cs
        .pointer("/state/waiting/reason")
        .and_then(Value::as_str)
        .unwrap_or("");
    let waiting_msg = cs
        .pointer("/state/waiting/message")
        .and_then(Value::as_str)
        .unwrap_or("");

    match waiting_reason {
        "ImagePullBackOff" | "ErrImagePull"
            if classify_pull_error(waiting_msg) == PullError::Transient => {}
        "ImagePullBackOff" | "ErrImagePull" | "InvalidImageName" | "ImageInspectError" => {
            return Some((
                TerminalReason::ImagePull,
                format!("pod {pod_name}/{container}: {waiting_reason}: {waiting_msg}"),
            ));
        }
        "CreateContainerConfigError" | "CreateContainerError" | "RunContainerError" => {
            return Some((
                TerminalReason::ContainerConfig,
                format!("pod {pod_name}/{container}: {waiting_reason}: {waiting_msg}"),
            ));
        }
        "CrashLoopBackOff" => {
            let restarts = restart_count(cs);
            if restarts >= CRASHLOOP_RESTART_THRESHOLD {
                // The last-termination reason is usually the real
                // story ("Error", "OOMKilled", "StartError").
                let last_reason = cs
                    .pointer("/lastState/terminated/reason")
                    .and_then(Value::as_str)
                    .unwrap_or("");
                let last_exit = cs
                    .pointer("/lastState/terminated/exitCode")
                    .and_then(Value::as_i64);
                let detail = match (last_reason, last_exit) {
                    ("", None) => String::new(),
                    ("", Some(code)) => format!(" (last exit={code})"),
                    (r, None) => format!(" (last={r})"),
                    (r, Some(code)) => format!(" (last={r} exit={code})"),
                };
                return Some((
                    TerminalReason::CrashLoop,
                    format!(
                        "pod {pod_name}/{container}: CrashLoopBackOff after {restarts} restarts{detail}"
                    ),
                ));
            }
        }
        _ => {}
    }

    // Also detect containers currently in a terminated state with a
    // non-zero exit code and enough restarts. This catches Job pods
    // between restart attempts; the container shows terminated/Error
    // rather than waiting/CrashLoopBackOff.
    let exit_code = cs
        .pointer("/state/terminated/exitCode")
        .and_then(Value::as_i64)?;
    let restarts = restart_count(cs);
    if exit_code == 0 || restarts < CRASHLOOP_RESTART_THRESHOLD {
        return None;
    }
    let term_reason = cs
        .pointer("/state/terminated/reason")
        .and_then(Value::as_str)
        .unwrap_or("Error");
    Some((
        TerminalReason::CrashLoop,
        format!(
            "pod {pod_name}/{container}: terminated with {term_reason} (exit={exit_code}) after {restarts} restarts"
        ),
    ))
}

/// Whether an image pull error can clear up on a later pull of the same image.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PullError {
    /// The registry or the network failed. The kubelet pulls again, and a
    /// later pull can succeed.
    Transient,
    /// The image reference, the registry's answer, or the credentials are
    /// wrong, so every later pull fails the same way.
    Permanent,
}

/// Phrases of pull errors that a later pull cannot fix. They are checked
/// before [`TRANSIENT_PULL_ERRORS`], so a message with both fails fast.
const PERMANENT_PULL_ERRORS: &[&str] = &[
    "manifest unknown",
    "not found",
    "unauthorized",
    "denied",
    "forbidden",
    "invalid reference format",
    "no matching manifest",
    "repository does not exist",
];

/// Phrases of pull errors that come from the network or an overloaded
/// registry. Each starts with a space or a separator so that a word such as
/// `timeout=` in a URL does not match.
const TRANSIENT_PULL_ERRORS: &[&str] = &[
    " timeout",
    "timeout exceeded",
    "deadline exceeded",
    "connection reset",
    "connection refused",
    " eof",
    "temporary failure in name resolution",
    "network is unreachable",
    "no route to host",
    "internal server error",
    "bad gateway",
    "service unavailable",
    "too many requests",
    "toomanyrequests",
];

/// Classify the message of an `ErrImagePull` or `ImagePullBackOff` container
/// state. A message Kix does not recognize counts as permanent. This includes
/// the bare `Back-off pulling image "x"` that kubelets before Kubernetes 1.30
/// write without the pull error.
pub fn classify_pull_error(message: &str) -> PullError {
    let message = message.to_lowercase();
    if PERMANENT_PULL_ERRORS.iter().any(|p| message.contains(p)) {
        return PullError::Permanent;
    }
    if TRANSIENT_PULL_ERRORS.iter().any(|p| message.contains(p)) {
        return PullError::Transient;
    }
    PullError::Permanent
}

/// Return the first container in `pod` whose image pull failed with a
/// transient error, as `pod <pod>/<container>: <reason>: <message>`. The
/// kubelet keeps pulling such an image, so the deploy keeps waiting and shows
/// this error if the wait runs out.
pub fn transient_pull_error(pod: &Value) -> Option<String> {
    let pod_name = pod
        .pointer("/metadata/name")
        .and_then(Value::as_str)
        .unwrap_or("?");
    ["/status/initContainerStatuses", "/status/containerStatuses"]
        .into_iter()
        .filter_map(|slot| pod.pointer(slot).and_then(Value::as_array))
        .flatten()
        .find_map(|cs| {
            let reason = cs
                .pointer("/state/waiting/reason")
                .and_then(Value::as_str)?;
            let message = cs
                .pointer("/state/waiting/message")
                .and_then(Value::as_str)
                .unwrap_or("");
            let pulling = matches!(reason, "ImagePullBackOff" | "ErrImagePull");
            (pulling && classify_pull_error(message) == PullError::Transient).then(|| {
                let container = cs.get("name").and_then(Value::as_str).unwrap_or("?");
                format!("pod {pod_name}/{container}: {reason}: {message}")
            })
        })
}

/// Return the Deployment condition that says its progress deadline passed.
fn progress_deadline(obj: &Value) -> Option<&Value> {
    obj.pointer("/status/conditions")
        .and_then(Value::as_array)?
        .iter()
        .find(|c| {
            let field = |name| c.get(name).and_then(Value::as_str);
            field("type") == Some("Progressing")
                && field("status") == Some("False")
                && field("reason") == Some("ProgressDeadlineExceeded")
        })
}

/// Classify workload-level terminal failures that don't require pod inspection.
/// Currently covers Deployment progress deadline and Job backoff limit.
pub fn classify_workload_terminal(
    obj: &Value,
    kind: GroupKind<'_>,
) -> Option<(TerminalReason, String)> {
    match kind {
        kinds::DEPLOYMENT => {
            let msg = progress_deadline(obj)?
                .get("message")
                .and_then(Value::as_str)
                .unwrap_or("progress deadline exceeded");
            Some((TerminalReason::ProgressDeadline, msg.to_string()))
        }
        kinds::JOB => {
            let failed = obj
                .pointer("/status/failed")
                .and_then(Value::as_i64)
                .unwrap_or(0);
            let backoff_limit = obj
                .pointer("/spec/backoffLimit")
                .and_then(Value::as_i64)
                .unwrap_or(6);
            if failed > backoff_limit {
                return Some((
                    TerminalReason::JobBackoffExceeded,
                    format!("Job failed {failed} times (backoffLimit={backoff_limit})"),
                ));
            }
            // Also honor the explicit Failed condition if the controller set one.
            if let Some(conditions) = obj.pointer("/status/conditions").and_then(Value::as_array) {
                for c in conditions {
                    let ctype = c.get("type").and_then(Value::as_str).unwrap_or("");
                    let status = c.get("status").and_then(Value::as_str).unwrap_or("");
                    if ctype == "Failed" && status == "True" {
                        let reason = c.get("reason").and_then(Value::as_str).unwrap_or("Failed");
                        let msg = c.get("message").and_then(Value::as_str).unwrap_or("");
                        return Some((
                            TerminalReason::JobBackoffExceeded,
                            format!("Job condition Failed: {reason}: {msg}"),
                        ));
                    }
                }
            }
            None
        }
        _ => None,
    }
}

/// Build a label selector string from a workload's `spec.selector.matchLabels`.
/// Returns `None` if the workload has no selector.
pub(super) fn workload_label_selector(obj: &Value) -> Option<String> {
    let labels = obj
        .pointer("/spec/selector/matchLabels")
        .and_then(Value::as_object)?;
    if labels.is_empty() {
        return None;
    }
    let mut parts: Vec<String> = labels
        .iter()
        .filter_map(|(k, v)| v.as_str().map(|s| format!("{k}={s}")))
        .collect();
    parts.sort();
    Some(parts.join(","))
}

/// Return true when the controller of a rollout workload has acted on the
/// current spec, that is when `status.observedGeneration` has reached
/// `metadata.generation`.
///
/// Until then the workload's status, its revision fields, and its pods all
/// describe the previous template. A deploy that restores an earlier template
/// would otherwise be judged by the pods of the template it is replacing.
/// Kinds without a rollout controller always count as observed.
pub(super) fn rollout_observed(obj: &DynamicObject, kind: GroupKind<'_>) -> bool {
    if !matches!(
        kind,
        kinds::DEPLOYMENT | kinds::STATEFUL_SET | kinds::DAEMON_SET
    ) {
        return true;
    }
    let Some(generation) = obj.metadata.generation else {
        return true;
    };
    obj.data
        .pointer("/status/observedGeneration")
        .and_then(Value::as_i64)
        .is_some_and(|observed| observed >= generation)
}

/// Which pods of a workload belong to its current revision.
enum RevisionPods {
    /// Pods whose labels also match this selector fragment.
    Matching(String),
    /// The kind has no revision label, so every selected pod counts.
    All,
    /// The controller has not created the current revision yet, so no pod
    /// can be judged.
    NotCreated,
}

fn owned_by(obj: &Value, uid: &str) -> bool {
    obj.pointer("/metadata/ownerReferences")
        .and_then(Value::as_array)
        .is_some_and(|refs| {
            refs.iter()
                .any(|r| r.get("uid").and_then(Value::as_str) == Some(uid))
        })
}

/// Return the ReplicaSet that runs a Deployment's current pod template.
///
/// The Deployment controller labels each ReplicaSet's template with
/// `pod-template-hash` and otherwise copies the Deployment's template. The
/// ReplicaSet whose template equals the Deployment's once that label is
/// removed is the current one. The highest `deployment.kubernetes.io/revision`
/// is not enough: when an earlier template comes back, the controller reuses
/// its old ReplicaSet and raises that revision only later.
pub(super) fn current_replicaset<'a>(
    deployment: &DynamicObject,
    replicasets: &'a [Value],
) -> Option<&'a Value> {
    let uid = deployment.metadata.uid.as_deref()?;
    let template = deployment.data.pointer("/spec/template")?;
    replicasets
        .iter()
        .filter(|rs| owned_by(rs, uid))
        .filter(|rs| {
            let Some(mut rs_template) = rs.pointer("/spec/template").cloned() else {
                return false;
            };
            if let Some(labels) = rs_template
                .pointer_mut("/metadata/labels")
                .and_then(Value::as_object_mut)
            {
                labels.remove("pod-template-hash");
            }
            &rs_template == template
        })
        .max_by_key(|rs| {
            rs.pointer("/metadata/annotations/deployment.kubernetes.io~1revision")
                .and_then(Value::as_str)
                .and_then(|r| r.parse::<i64>().ok())
                .unwrap_or(0)
        })
}

/// Return the `controller-revision-hash` of a DaemonSet's current
/// ControllerRevision, the owned one with the highest `revision`.
///
/// The DaemonSet controller raises a reused revision before it records
/// `observedGeneration`, so the highest revision is current once
/// [`rollout_observed`] holds.
pub(super) fn current_daemonset_revision_hash(
    daemonset: &DynamicObject,
    revisions: &[Value],
) -> Option<String> {
    let uid = daemonset.metadata.uid.as_deref()?;
    revisions
        .iter()
        .filter(|rev| owned_by(rev, uid))
        .max_by_key(|rev| rev.get("revision").and_then(Value::as_i64).unwrap_or(0))?
        .pointer("/metadata/labels/controller-revision-hash")
        .and_then(Value::as_str)
        .map(str::to_string)
}

/// List the objects of one `apps/v1` kind that match `selector`, with their
/// metadata. Returns `None` on API errors.
async fn list_apps_objects(
    client: &Client,
    namespace: &str,
    kind: &str,
    plural: &str,
    selector: &str,
) -> Option<Vec<Value>> {
    let ar = ApiResource {
        group: "apps".into(),
        version: "v1".into(),
        api_version: "apps/v1".into(),
        kind: kind.into(),
        plural: plural.into(),
    };
    let api: Api<DynamicObject> = Api::namespaced_with(client.clone(), namespace, &ar);
    let lp = kube::api::ListParams::default().labels(selector);
    let list = api.list(&lp).await.ok()?;
    Some(
        list.items
            .into_iter()
            .filter_map(|o| serde_json::to_value(o).ok())
            .collect(),
    )
}

/// Find which of a workload's pods belong to its current revision.
///
/// A workload's `spec.selector.matchLabels` matches pods from all revisions,
/// including pods from a previous revision that a rollout is replacing.
/// Restricting to the current revision means terminal failures come only from
/// the rollout in progress. Call this only once [`rollout_observed`] holds.
async fn current_revision_pods(
    client: &Client,
    obj: &DynamicObject,
    kind: GroupKind<'_>,
    namespace: &str,
    selector: &str,
) -> RevisionPods {
    match kind {
        // The StatefulSet controller publishes the current revision in
        // `status.updateRevision` and stamps it on each pod.
        kinds::STATEFUL_SET => match obj
            .data
            .pointer("/status/updateRevision")
            .and_then(Value::as_str)
        {
            Some(rev) => RevisionPods::Matching(format!("controller-revision-hash={rev}")),
            None => RevisionPods::NotCreated,
        },
        kinds::DEPLOYMENT => {
            let Some(replicasets) =
                list_apps_objects(client, namespace, "ReplicaSet", "replicasets", selector).await
            else {
                return RevisionPods::All;
            };
            match current_replicaset(obj, &replicasets)
                .and_then(|rs| rs.pointer("/spec/selector/matchLabels/pod-template-hash"))
                .and_then(Value::as_str)
            {
                Some(hash) => RevisionPods::Matching(format!("pod-template-hash={hash}")),
                None => RevisionPods::NotCreated,
            }
        }
        kinds::DAEMON_SET => {
            let Some(revisions) = list_apps_objects(
                client,
                namespace,
                "ControllerRevision",
                "controllerrevisions",
                selector,
            )
            .await
            else {
                return RevisionPods::All;
            };
            match current_daemonset_revision_hash(obj, &revisions) {
                Some(hash) => RevisionPods::Matching(format!("controller-revision-hash={hash}")),
                None => RevisionPods::NotCreated,
            }
        }
        _ => RevisionPods::All,
    }
}

/// List pods matching a workload's label selector, or `None` when the API
/// refuses or fails the request.
async fn try_list_pods(
    client: &Client,
    namespace: &str,
    label_selector: &str,
) -> Option<Vec<Value>> {
    let pod_ar = ApiResource {
        group: "".into(),
        version: "v1".into(),
        api_version: "v1".into(),
        kind: "Pod".into(),
        plural: "pods".into(),
    };
    let api: Api<DynamicObject> = Api::namespaced_with(client.clone(), namespace, &pod_ar);
    let lp = kube::api::ListParams::default().labels(label_selector);
    match api.list(&lp).await {
        // `DynamicObject::data` leaves out `metadata`, which the pod name in
        // failure messages comes from, so serialize the whole object.
        Ok(list) => Some(
            list.items
                .into_iter()
                .filter_map(|p| serde_json::to_value(p).ok())
                .collect(),
        ),
        Err(e) => {
            tracing::debug!(
                namespace = namespace,
                selector = label_selector,
                error = %e,
                "failed to list a workload's pods; skipping pod-level checks"
            );
            None
        }
    }
}

/// List pods matching a workload's label selector. Returns an empty `Vec` on
/// API errors so the terminal classifier can continue using workload-level
/// signals.
async fn list_pods_for_workload(
    client: &Client,
    namespace: &str,
    label_selector: &str,
) -> Vec<Value> {
    try_list_pods(client, namespace, label_selector)
        .await
        .unwrap_or_default()
}

/// Return true for the kinds that roll pods from one revision to the next.
pub fn is_rollout(kind: GroupKind<'_>) -> bool {
    matches!(
        kind,
        kinds::DEPLOYMENT | kinds::STATEFUL_SET | kinds::DAEMON_SET
    )
}

/// What one read of a rollout workload's pods found.
#[derive(Debug, Clone)]
pub struct RolloutPods {
    /// The pods of the current revision.
    pub current: Vec<Value>,
    /// Whether `current` holds only the current revision's pods. It is false
    /// when the revision could not be read and `current` holds every pod
    /// the selector matches.
    pub exact: bool,
    /// What to do about the pods that hold back a StatefulSet's update
    /// ([`statefulset_held_pods`]).
    pub held: Option<String>,
}

/// Read the pods of a Deployment, StatefulSet, or DaemonSet. Return `None`
/// for another kind, for a workload whose controller has not acted on its
/// current spec ([`rollout_observed`]), when its current revision does not
/// exist yet, or when the pods cannot be listed.
///
/// A Deployment costs two list requests (its ReplicaSets, then the pods of
/// the current one), a DaemonSet two (its ControllerRevisions, then the
/// pods), and a StatefulSet one, because its pods carry the revision label
/// that `status.updateRevision` names.
pub(super) async fn read_rollout_pods(
    client: &Client,
    obj: &DynamicObject,
    kind: GroupKind<'_>,
) -> Option<RolloutPods> {
    if !is_rollout(kind) || !rollout_observed(obj, kind) {
        return None;
    }
    let selector = workload_label_selector(&obj.data)?;
    let namespace = obj.metadata.namespace.as_deref().unwrap_or("default");
    if kind == kinds::STATEFUL_SET {
        let update = obj
            .data
            .pointer("/status/updateRevision")
            .and_then(Value::as_str)?;
        let all = try_list_pods(client, namespace, &selector).await?;
        let held = statefulset_held_pods(obj, &all);
        let current = all
            .into_iter()
            .filter(|p| {
                p.pointer("/metadata/labels/controller-revision-hash")
                    .and_then(Value::as_str)
                    == Some(update)
            })
            .collect();
        return Some(RolloutPods {
            current,
            held,
            exact: true,
        });
    }
    let (selector, exact) =
        match current_revision_pods(client, obj, kind, namespace, &selector).await {
            RevisionPods::Matching(revision) => (format!("{selector},{revision}"), true),
            RevisionPods::All => (selector, false),
            RevisionPods::NotCreated => return None,
        };
    let current = try_list_pods(client, namespace, &selector).await?;
    Some(RolloutPods {
        current,
        held: None,
        exact,
    })
}

/// Return true if `kind` creates pods that can be inspected for terminal
/// container failures.
fn has_pods(kind: GroupKind<'_>) -> bool {
    matches!(
        kind,
        kinds::DEPLOYMENT
            | kinds::STATEFUL_SET
            | kinds::DAEMON_SET
            | kinds::JOB
            | kinds::REPLICA_SET
    )
}

/// Result of a terminal-failure and progress scan against the live cluster.
/// Retains the fetched pods so the poll loop can reuse them when computing the
/// progress fingerprint without a second `list pods` request.
#[derive(Default)]
pub(super) struct ScanResult {
    pub terminal: Option<(TerminalReason, String)>,
    pub pods: Vec<Value>,
    /// A transient image pull error the kubelet is retrying; see
    /// [`transient_pull_error`].
    pub pull_retrying: Option<String>,
    /// The pods of a rollout workload, when the scan read them. `pods` then
    /// holds the same current-revision pods.
    pub rollout: Option<RolloutPods>,
    /// The crash loops waiting for a restart, as `(pod, container)`
    /// ([`Restarts`]).
    pub awaiting_restart: Vec<(String, String)>,
}

/// Extract the termination message lines from the most recently started pod.
///
/// With `terminationMessagePolicy: FallbackToLogsOnError`, the kubelet copies
/// the tail of a container's log into
/// `status.containerStatuses[].state.terminated.message` when the container
/// exits non-zero. Only the newest pod by `status.startTime` is inspected so
/// Jobs with multiple attempts report output from the final attempt. Reads
/// `state.terminated` first, then falls back to `lastState.terminated`. Lines
/// are prefixed with `<container>: ` when multiple containers produced output,
/// and truncated to the last [`TERMINATION_OUTPUT_LINES`] lines.
pub(crate) fn termination_output(pods: &[Value]) -> Vec<String> {
    let newest = pods.iter().max_by_key(|p| {
        p.pointer("/status/startTime")
            .or_else(|| p.pointer("/metadata/creationTimestamp"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string()
    });
    let mut per_container: Vec<(String, Vec<String>)> = Vec::new();
    if let Some(statuses) = newest.and_then(|pod| {
        pod.pointer("/status/containerStatuses")
            .and_then(Value::as_array)
    }) {
        for cs in statuses {
            let name = cs.get("name").and_then(Value::as_str).unwrap_or("");
            let message = cs
                .pointer("/state/terminated/message")
                .or_else(|| cs.pointer("/lastState/terminated/message"))
                .and_then(Value::as_str)
                .unwrap_or("");
            let mut lines: Vec<String> = message.lines().map(str::to_string).collect();
            while lines.last().is_some_and(|l| l.trim().is_empty()) {
                lines.pop();
            }
            if !lines.is_empty() {
                per_container.push((name.to_string(), lines));
            }
        }
    }
    let prefix = per_container.len() > 1;
    let mut all: Vec<String> = per_container
        .into_iter()
        .flat_map(|(name, lines)| {
            lines
                .into_iter()
                .map(move |l| if prefix { format!("{name}: {l}") } else { l })
        })
        .collect();
    if all.len() > TERMINATION_OUTPUT_LINES {
        let dropped = all.len() - TERMINATION_OUTPUT_LINES;
        all = all.split_off(dropped);
        all.insert(0, format!("... {dropped} earlier lines, see kubectl logs"));
    }
    all
}

/// How many lines of a failed container's output the deploy shows.
pub(crate) const TERMINATION_OUTPUT_LINES: usize = 20;

/// Scan for terminal failures: check workload-level signals first, then
/// pod-level signals for pod-backed kinds. Return on the first hit in
/// `terminal`, while retaining the fetched pods so the caller can reuse them
/// for progress fingerprinting. On a Job-level hit, list the Job's pods once
/// more so the failure includes container output.
///
/// A rollout workload whose controller has not yet acted on the current spec
/// is not judged at all, because every signal it has describes the old spec.
///
/// With `restarts`, the first pods the scan reads, and the progress
/// deadline as the first scan finds it, are noted in it. A crash loop whose restart count has not
/// moved since then comes back in `awaiting_restart` instead of `terminal`.
/// A progress deadline that had passed when it was noted does not count. A
/// failed Job always counts, because it does not run again.
pub(super) async fn scan_terminal(
    client: &Client,
    obj: &DynamicObject,
    kind: GroupKind<'_>,
    namespace: &str,
    mut restarts: Option<&mut Restarts>,
) -> ScanResult {
    if !rollout_observed(obj, kind) {
        return ScanResult::default();
    }
    let deadline_passed_at = progress_deadline(&obj.data).map(|condition| {
        condition
            .get("lastTransitionTime")
            .and_then(Value::as_str)
            .unwrap_or_default()
    });
    let noted_deadline = restarts
        .as_deref_mut()
        .is_some_and(|restarts| restarts.deadline_is_noted(deadline_passed_at));
    if let Some(hit) = classify_workload_terminal(&obj.data, kind)
        && !(hit.0 == TerminalReason::ProgressDeadline && noted_deadline)
    {
        let pods = match (kind, workload_label_selector(&obj.data)) {
            (kinds::JOB, Some(selector)) => {
                list_pods_for_workload(client, namespace, &selector).await
            }
            _ => Vec::new(),
        };
        return ScanResult {
            terminal: Some(hit),
            pods,
            ..ScanResult::default()
        };
    }
    if is_rollout(kind) {
        let Some(rollout) = read_rollout_pods(client, obj, kind).await else {
            return ScanResult::default();
        };
        let pods = rollout.current.clone();
        // Only pods known to be of the current revision can show whether the
        // current pod template got its cloud identity, because older pods may
        // run an older identity.
        let identity = if rollout.exact {
            obj.metadata
                .annotations
                .as_ref()
                .and_then(identity_env)
                .and_then(|expected| {
                    pods.iter()
                        .find_map(|p| classify_pod_identity(p, &expected))
                        .map(|m| (TerminalReason::CloudIdentityNotApplied, m))
                })
        } else {
            None
        };
        if let Some(restarts) = restarts.as_deref_mut() {
            restarts.note(&pods);
        }
        let evidence = pods_evidence(&pods, restarts.as_deref_mut());
        return ScanResult {
            terminal: identity.or(evidence.terminal),
            pull_retrying: pods.iter().find_map(transient_pull_error),
            pods,
            rollout: Some(rollout),
            awaiting_restart: evidence.awaiting_restart,
        };
    }
    if !has_pods(kind) {
        return ScanResult::default();
    }
    let Some(selector) = workload_label_selector(&obj.data) else {
        return ScanResult::default();
    };
    let selector = match current_revision_pods(client, obj, kind, namespace, &selector).await {
        RevisionPods::Matching(revision) => format!("{selector},{revision}"),
        RevisionPods::All => selector,
        RevisionPods::NotCreated => return ScanResult::default(),
    };
    let Some(pods) = try_list_pods(client, namespace, &selector).await else {
        return ScanResult::default();
    };
    if let Some(restarts) = restarts.as_deref_mut() {
        restarts.note(&pods);
    }
    let evidence = pods_evidence(&pods, restarts);
    let pull_retrying = pods.iter().find_map(transient_pull_error);
    ScanResult {
        terminal: evidence.terminal,
        pods,
        pull_retrying,
        rollout: None,
        awaiting_restart: evidence.awaiting_restart,
    }
}

/// Return why a Deployment, StatefulSet, or DaemonSet is not ready. Both a
/// deploy's wait and `kix status` describe a workload with this function.
///
/// With `pods`, read from the cluster by [`read_rollout_pods`], it counts the
/// ready pods of the current revision and says why the first one that is not
/// ready waits. The workload's own counts cannot say this, because a
/// Deployment's `readyReplicas` also counts pods of the old revision. It then
/// adds what holds back a StatefulSet's update. Without `pods`, and for a
/// workload being deleted or with a declared readiness rule, it returns
/// [`super::not_ready_reason`], which reads only the object.
pub fn rollout_not_ready_reason(
    obj: &DynamicObject,
    kind: GroupKind<'_>,
    pods: Option<&RolloutPods>,
) -> String {
    let fallback = || super::declared::not_ready_reason(obj, kind);
    let Some(pods) = pods else {
        return fallback();
    };
    if super::deletion_reason(obj).is_some() || super::declared::declared_rule(obj).is_some() {
        return fallback();
    }
    let desired = match kind {
        kinds::DEPLOYMENT | kinds::STATEFUL_SET => obj
            .data
            .pointer("/spec/replicas")
            .and_then(Value::as_i64)
            .unwrap_or(1),
        kinds::DAEMON_SET => match obj
            .data
            .pointer("/status/desiredNumberScheduled")
            .and_then(Value::as_i64)
        {
            Some(desired) => desired,
            None => return fallback(),
        },
        _ => return fallback(),
    };
    let current: Vec<&Value> = pods
        .current
        .iter()
        .filter(|p| p.pointer("/metadata/deletionTimestamp").is_none())
        .collect();
    let ready = current.iter().filter(|p| pod_ready(p)).count();
    let mut message = format!("{ready}/{desired} updated pods ready");
    if kind == kinds::DEPLOYMENT {
        let total = obj
            .data
            .pointer("/status/replicas")
            .and_then(Value::as_i64)
            .unwrap_or(0);
        let updated = obj
            .data
            .pointer("/status/updatedReplicas")
            .and_then(Value::as_i64)
            .unwrap_or(0);
        match total - updated {
            n if n <= 0 => {}
            1 => message.push_str(", 1 old pod still running"),
            n => message.push_str(&format!(", {n} old pods still running")),
        }
    }
    // The note counts pods of every revision, so it follows the old pods.
    message.push_str(&super::declared::availability_note(&obj.data, kind));
    if let Some(waiting) = current.iter().find_map(|p| pod_not_ready_reason(p)) {
        message.push_str("; ");
        message.push_str(&waiting);
    }
    if let Some(held) = &pods.held {
        message.push_str(". ");
        message.push_str(held);
    }
    message
}

/// Read a workload's pods and return [`rollout_not_ready_reason`] for it.
/// `kix status` calls it for a workload that is not ready, so it describes
/// the workload as a deploy's wait does. Another kind gets
/// [`super::not_ready_reason`] and costs no request.
pub async fn live_not_ready_reason(
    client: &Client,
    obj: &DynamicObject,
    kind: GroupKind<'_>,
) -> String {
    let pods = read_rollout_pods(client, obj, kind).await;
    rollout_not_ready_reason(obj, kind, pods.as_ref())
}

/// Return true when a pod's `Ready` condition is `True`.
pub(super) fn pod_ready(pod: &Value) -> bool {
    pod_condition(pod, "Ready").and_then(|c| c.get("status").and_then(Value::as_str))
        == Some("True")
}

fn pod_condition<'a>(pod: &'a Value, condition_type: &str) -> Option<&'a Value> {
    pod.pointer("/status/conditions")?
        .as_array()?
        .iter()
        .find(|c| c.get("type").and_then(Value::as_str) == Some(condition_type))
}

/// Return why a pod is not ready, in the words of the scheduler or the
/// kubelet, or `None` for a ready pod. A pod the scheduler cannot place
/// reports `PodScheduled=False` with the scheduler's message. A placed pod
/// names its first container that waits, or that runs and is not ready.
pub(super) fn pod_not_ready_reason(pod: &Value) -> Option<String> {
    if pod_ready(pod) {
        return None;
    }
    let name = pod
        .pointer("/metadata/name")
        .and_then(Value::as_str)
        .unwrap_or("?");
    if let Some(c) = pod_condition(pod, "PodScheduled")
        && c.get("status").and_then(Value::as_str) == Some("False")
    {
        let text = c
            .get("message")
            .or_else(|| c.get("reason"))
            .and_then(Value::as_str)
            .unwrap_or("not scheduled");
        return Some(format!("pod {name} cannot be scheduled: {text}"));
    }
    for slot in ["/status/initContainerStatuses", "/status/containerStatuses"] {
        let Some(statuses) = pod.pointer(slot).and_then(Value::as_array) else {
            continue;
        };
        for cs in statuses {
            let container = cs.get("name").and_then(Value::as_str).unwrap_or("?");
            if let Some(reason) = cs.pointer("/state/waiting/reason").and_then(Value::as_str) {
                return Some(
                    match cs.pointer("/state/waiting/message").and_then(Value::as_str) {
                        Some(m) if !m.is_empty() => {
                            format!("pod {name}/{container} is waiting: {reason}: {m}")
                        }
                        _ => format!("pod {name}/{container} is waiting: {reason}"),
                    },
                );
            }
            if slot == "/status/containerStatuses"
                && cs.pointer("/state/running").is_some()
                && cs.get("ready").and_then(Value::as_bool) == Some(false)
            {
                return Some(format!(
                    "pod {name}/{container} is running, but its readiness probe has not passed"
                ));
            }
        }
    }
    let phase = pod
        .pointer("/status/phase")
        .and_then(Value::as_str)
        .unwrap_or("Unknown");
    Some(format!("pod {name} is {phase}"))
}

/// Return what to do about the pods that hold back a StatefulSet's rolling
/// update, or `None` when none do.
///
/// With `podManagementPolicy: OrderedReady` (the default) and the
/// `RollingUpdate` strategy, the StatefulSet controller replaces no pod while
/// any of its pods is not ready. A pod left on an older revision that is not
/// ready therefore stays on that revision, even after its template is
/// reverted to one that works. The Kubernetes documentation calls this a
/// forced rollback and tells the user to delete the pod. `pods` are the pods
/// the StatefulSet's selector matches.
pub(super) fn statefulset_held_pods(sts: &DynamicObject, pods: &[Value]) -> Option<String> {
    let data = &sts.data;
    let policy = data
        .pointer("/spec/podManagementPolicy")
        .and_then(Value::as_str)
        .unwrap_or("OrderedReady");
    let strategy = data
        .pointer("/spec/updateStrategy/type")
        .and_then(Value::as_str)
        .unwrap_or("RollingUpdate");
    if policy != "OrderedReady" || strategy != "RollingUpdate" {
        return None;
    }
    let update = data
        .pointer("/status/updateRevision")
        .and_then(Value::as_str)?;
    let uid = sts.metadata.uid.as_deref();
    let held: Vec<(&str, &str)> = pods
        .iter()
        .filter(|p| uid.is_none_or(|uid| owned_by(p, uid)))
        .filter(|p| p.pointer("/metadata/deletionTimestamp").is_none())
        .filter(|p| !pod_ready(p))
        .filter_map(|p| {
            let revision = p
                .pointer("/metadata/labels/controller-revision-hash")
                .and_then(Value::as_str)?;
            let name = p.pointer("/metadata/name").and_then(Value::as_str)?;
            (revision != update).then_some((name, revision))
        })
        .collect();
    if held.is_empty() {
        return None;
    }
    let names: Vec<&str> = held.iter().map(|(name, _)| *name).collect();
    let listed = held
        .iter()
        .map(|(name, revision)| format!("{name} (revision {revision})"))
        .collect::<Vec<_>>()
        .join(", ");
    let namespace = sts.metadata.namespace.as_deref().unwrap_or("default");
    let command = format!("kubectl delete pod -n {namespace} {}", names.join(" "));
    let rule = "With OrderedReady pod management, Kubernetes will not replace pods \
                while any pod in the StatefulSet is not ready.";
    Some(if let [(name, revision)] = held.as_slice() {
        format!(
            "Pod {name} is not ready and is still on revision {revision} (current revision: {update}). {rule} \
             If it does not become ready, delete it so the StatefulSet recreates it on the current revision: {command}"
        )
    } else {
        format!(
            "Pods {listed} are not ready (current revision: {update}). {rule} \
             If they do not become ready, delete them so the StatefulSet recreates them on the current revision: {command}"
        )
    })
}

/// Build a stable string fingerprint of a resource's progress state.
///
/// Whenever this fingerprint changes between two polls, Kix treats it as
/// forward progress and resets the idle timer. Kix declares a no-progress
/// timeout only if the fingerprint remains unchanged for the full idle budget.
///
/// Includes the readiness message, the object's status without its times
/// ([`without_times`]), and aggregated pod state: phase counts, total restart
/// count, and distinct waiting reasons. The whole status counts because the
/// field a readiness rule compares can hold one word, such as `InProgress`,
/// for a rolling update of many pods, while the controller counts the
/// finished pods in another field.
///
/// A Pod is the exception: while a failed image pull is retried, its status
/// moves between `ErrImagePull` and `ImagePullBackOff` without progress.
///
/// A status can also change without progress, such as a retry counter. It
/// then keeps the idle timer from running out, and the total limit
/// ([`super::total_limit`]) ends the wait.
pub(super) fn progress_fingerprint(
    obj: &DynamicObject,
    kind: GroupKind<'_>,
    pods: &[Value],
) -> String {
    use std::collections::BTreeMap;

    let mut parts: Vec<String> = Vec::with_capacity(5);
    parts.push(readiness_message(obj, kind));

    if kind != kinds::POD
        && let Some(status) = obj.data.get("status")
    {
        parts.push(format!("status={}", without_times(status)));
    }

    if !pods.is_empty() {
        let mut phases: BTreeMap<&str, usize> = BTreeMap::new();
        let mut total_restarts: i64 = 0;
        let mut waiting_reasons: std::collections::BTreeSet<&str> =
            std::collections::BTreeSet::new();

        for p in pods {
            let phase = p
                .pointer("/status/phase")
                .and_then(Value::as_str)
                .unwrap_or("?");
            *phases.entry(phase).or_insert(0) += 1;

            for slot in ["/status/initContainerStatuses", "/status/containerStatuses"] {
                if let Some(arr) = p.pointer(slot).and_then(Value::as_array) {
                    for cs in arr {
                        total_restarts +=
                            cs.get("restartCount").and_then(Value::as_i64).unwrap_or(0);
                        if let Some(r) = cs.pointer("/state/waiting/reason").and_then(Value::as_str)
                        {
                            // The kubelet moves a failing pull between these
                            // two states on every retry, which is not progress.
                            waiting_reasons.insert(match r {
                                "ErrImagePull" => "ImagePullBackOff",
                                other => other,
                            });
                        }
                        // Include the running and terminated states in the fingerprint
                        // because transitioning from waiting to running is forward
                        // progress even before workload counters update.
                        if cs.pointer("/state/running").is_some() {
                            waiting_reasons.insert("__running__");
                        }
                        if cs.pointer("/state/terminated").is_some() {
                            waiting_reasons.insert("__terminated__");
                        }
                    }
                }
            }
        }

        parts.push(format!("phases={phases:?}"));
        parts.push(format!("rc={total_restarts}"));
        parts.push(format!("waiting={waiting_reasons:?}"));
    }

    parts.join("|")
}

/// Return `status` without the strings that are an RFC 3339 time. A
/// controller that only writes when it last looked made no progress.
fn without_times(status: &Value) -> Value {
    let is_time = |v: &Value| {
        v.as_str()
            .is_some_and(|s| chrono::DateTime::parse_from_rfc3339(s).is_ok())
    };
    match status {
        Value::Object(fields) => fields
            .iter()
            .filter(|(_, v)| !is_time(v))
            .map(|(k, v)| (k.clone(), without_times(v)))
            .collect(),
        Value::Array(items) => items
            .iter()
            .filter(|v| !is_time(v))
            .map(without_times)
            .collect(),
        other => other.clone(),
    }
}
