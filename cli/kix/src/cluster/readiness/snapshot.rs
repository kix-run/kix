//! What a workload looked like before this deploy changed something it
//! depends on, so that a readiness wait can tell a failure that came after
//! the change from one that came before it.

use std::collections::HashMap;

use kube::{
    Client,
    api::{Api, DynamicObject},
    discovery::{ApiResource, Scope},
};
use serde_json::Value;

use super::terminal::{
    TerminalReason, has_pods, restart_count, try_list_pods, workload_label_selector,
};
use crate::cluster::discovery;
use crate::manifest::types::ResourceId;

/// The pods and the progress deadline of a workload before this deploy
/// changed something it depends on. A node that applies the workload takes
/// it before the apply, and a node that leaves the workload as it was takes
/// it before its readiness wait.
///
/// A failure that Kubernetes retries counts only when it comes from a run
/// that started after the snapshot ([`Snapshot::is_current`]). This
/// compares only values the cluster reports, so the clocks of the cluster
/// and of the machine that runs Kix do not matter. An empty snapshot has no
/// pods, so every failure counts.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Snapshot {
    /// The containers of each pod, by pod uid.
    pods: HashMap<String, Vec<Container>>,
    /// The update time of the Deployment's `ProgressDeadlineExceeded`
    /// condition, or `None` when it had none.
    deadline: Option<String>,
}

/// One container status of a pod in a [`Snapshot`].
#[derive(Debug, Clone, PartialEq, Eq)]
struct Container {
    init: bool,
    name: String,
    restarts: i64,
    /// The container IDs of the runs the status names: the current run and
    /// the last one that ended.
    runs: Vec<String>,
    waiting: Option<Waiting>,
}

/// Why a container waits, with the error the kubelet reports.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Waiting {
    reason: String,
    /// `None` when the kubelet gives no error, as kubelets before
    /// Kubernetes 1.32 do during an image pull back-off.
    message: Option<String>,
}

impl Waiting {
    /// Return whether `self` and `other` report the same error. A side
    /// without a message can only be compared by its reason.
    fn same(&self, other: &Waiting) -> bool {
        self.reason == other.reason
            && match (&self.message, &other.message) {
                (Some(a), Some(b)) => a == b,
                _ => true,
            }
    }
}

impl Snapshot {
    /// Build a snapshot of `workload` and its `pods`. Pass `None` for a
    /// workload that does not exist yet.
    pub(super) fn new(workload: Option<&Value>, pods: &[Value]) -> Snapshot {
        let mut recorded = HashMap::new();
        for pod in pods {
            let Some(uid) = pod.pointer("/metadata/uid").and_then(Value::as_str) else {
                continue;
            };
            let containers = statuses(pod)
                .map(|(init, cs)| Container {
                    init,
                    name: container_name(cs).to_string(),
                    restarts: restart_count(cs),
                    runs: runs(cs),
                    waiting: waiting(cs),
                })
                .collect();
            recorded.insert(uid.to_string(), containers);
        }
        Snapshot {
            pods: recorded,
            deadline: workload.and_then(deadline_updated),
        }
    }

    /// Return whether the failure `reason` that container status `cs` of
    /// `pod` reports happened after the snapshot.
    ///
    /// It did when the pod or the container is not in the snapshot. A crash
    /// counts when the run that ended is not one the snapshot names, by its
    /// container ID. Without a container ID, it counts when the
    /// `restartCount` differs from the snapshot. The count can also go down,
    /// for example when a node restarts and its container runtime loses the
    /// old containers. A crash of a run that was already going at the
    /// snapshot does not count, because that run started before this deploy
    /// changed anything.
    ///
    /// An image pull or container config error counts when the
    /// `restartCount` differs or the container waits with another reason or
    /// error than at the snapshot. The kubelet reports these when it tries to
    /// start the container, so a changed error comes from a later attempt.
    pub(super) fn is_current(
        &self,
        pod: &Value,
        init: bool,
        cs: &Value,
        reason: &TerminalReason,
    ) -> bool {
        let uid = pod.pointer("/metadata/uid").and_then(Value::as_str);
        let Some(containers) = uid.and_then(|uid| self.pods.get(uid)) else {
            return true;
        };
        let name = container_name(cs);
        let Some(seen) = containers.iter().find(|c| c.init == init && c.name == name) else {
            return true;
        };
        let restarted = restart_count(cs) != seen.restarts;
        match reason {
            TerminalReason::ImagePull | TerminalReason::ContainerConfig => {
                restarted
                    || match (waiting(cs), &seen.waiting) {
                        (Some(now), Some(then)) => !now.same(then),
                        (now, then) => now.is_some() != then.is_some(),
                    }
            }
            _ => match ended_run(cs) {
                Some(id) => !seen.runs.iter().any(|run| run == id),
                None => restarted,
            },
        }
    }

    /// Return whether the progress deadline `workload` reports passing is
    /// the one it had passed at the snapshot. The Deployment controller
    /// updates the condition when the deadline passes again.
    pub(super) fn deadline_is_stale(&self, workload: &Value) -> bool {
        self.deadline.is_some() && deadline_updated(workload) == self.deadline
    }
}

/// Read the workload `rid` names and the pods its selector matches, of
/// every revision, into a [`Snapshot`].
///
/// A workload that does not exist yet, one without a selector, a kind that
/// runs no pods, and a read that fails all give a snapshot without pods, in
/// which every pod counts as new.
pub(crate) async fn take_snapshot(
    client: &Client,
    ar: &ApiResource,
    scope: &Scope,
    rid: &ResourceId,
) -> Snapshot {
    let kind = rid.group_kind();
    if !has_pods(kind) {
        return Snapshot::default();
    }
    let api: Api<DynamicObject> = discovery::api_for(client, ar, scope, rid);
    let Ok(Some(obj)) = api.get_opt(&rid.name).await else {
        return Snapshot::default();
    };
    let namespace = obj.metadata.namespace.as_deref().unwrap_or("default");
    let pods = match workload_label_selector(&obj.data) {
        Some(selector) => try_list_pods(client, namespace, &selector)
            .await
            .unwrap_or_default(),
        None => Vec::new(),
    };
    Snapshot::new(Some(&obj.data), &pods)
}

/// Return the update time of a Deployment's `ProgressDeadlineExceeded`
/// condition (`lastUpdateTime`, else `lastTransitionTime`), as written,
/// or `None` when it has no such condition. A condition without either
/// time gives an empty string.
fn deadline_updated(workload: &Value) -> Option<String> {
    let condition = workload
        .pointer("/status/conditions")?
        .as_array()?
        .iter()
        .find(|c| {
            c.get("type").and_then(Value::as_str) == Some("Progressing")
                && c.get("status").and_then(Value::as_str) == Some("False")
                && c.get("reason").and_then(Value::as_str) == Some("ProgressDeadlineExceeded")
        })?;
    Some(
        condition
            .get("lastUpdateTime")
            .or_else(|| condition.get("lastTransitionTime"))
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
    )
}

fn statuses(pod: &Value) -> impl Iterator<Item = (bool, &Value)> {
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

fn container_name(cs: &Value) -> &str {
    cs.get("name").and_then(Value::as_str).unwrap_or("?")
}

/// Return the container IDs of the runs that container status `cs` names.
fn runs(cs: &Value) -> Vec<String> {
    [
        "/containerID",
        "/state/terminated/containerID",
        "/lastState/terminated/containerID",
    ]
    .into_iter()
    .filter_map(|p| cs.pointer(p).and_then(Value::as_str))
    .filter(|id| !id.is_empty())
    .map(str::to_string)
    .collect()
}

/// Return the container ID of the run whose end a crash reports: the run
/// that has just ended, else the last one that ended before it.
fn ended_run(cs: &Value) -> Option<&str> {
    [
        "/state/terminated/containerID",
        "/lastState/terminated/containerID",
    ]
    .into_iter()
    .filter_map(|p| cs.pointer(p).and_then(Value::as_str))
    .find(|id| !id.is_empty())
}

/// Return why a container waits and the error it reports.
///
/// The kubelet moves a failing pull between `ErrImagePull` and
/// `ImagePullBackOff` on every retry, so both read as one reason. From
/// Kubernetes 1.32, during the back-off it writes `Back-off pulling image
/// "<image>": ErrImagePull: ` before the error of the last pull, so that
/// prefix is removed. Earlier kubelets write the first part alone.
fn waiting(cs: &Value) -> Option<Waiting> {
    let reason = cs
        .pointer("/state/waiting/reason")
        .and_then(Value::as_str)?;
    let message = cs
        .pointer("/state/waiting/message")
        .and_then(Value::as_str)
        .unwrap_or("");
    let message = match message.strip_prefix("Back-off pulling image \"") {
        Some(rest) => rest.split_once('"').map_or("", |(_, rest)| rest),
        None => message,
    };
    let message = message.strip_prefix(": ").unwrap_or(message);
    let message = message.strip_prefix("ErrImagePull: ").unwrap_or(message);
    Some(Waiting {
        reason: match reason {
            "ErrImagePull" => "ImagePullBackOff".to_string(),
            other => other.to_string(),
        },
        message: (!message.is_empty()).then(|| message.to_string()),
    })
}
