//! What a readiness wait saw when it started, so that it can tell a failure
//! that happened during the wait from one that happened before it.

use std::collections::HashMap;

use serde_json::Value;

use super::terminal::{TerminalReason, restart_count};

/// The pods and the progress deadline of a workload when a readiness wait
/// started. The wait takes one when this deploy changed something the
/// workload depends on, because a failure from before that change may be
/// one the change fixed.
///
/// A failure that Kubernetes retries counts only when it comes from a run
/// that started after the snapshot ([`Snapshot::is_current`]). This
/// compares only values the cluster reports, so the clocks of the cluster
/// and of the machine that runs Kix do not matter.
#[derive(Debug, Default)]
pub(super) struct Snapshot {
    /// The containers of each pod, by pod uid. `None` until the wait first
    /// reads the pods.
    pods: Option<HashMap<String, Vec<Container>>>,
    /// `None` until the wait first reads the workload. Then the update time
    /// of the Deployment's `ProgressDeadlineExceeded` condition, or
    /// `Some(None)` when it had none.
    deadline: Option<Option<String>>,
}

/// One container status of a pod in a [`Snapshot`].
#[derive(Debug)]
struct Container {
    init: bool,
    name: String,
    restarts: i64,
    waiting: Option<String>,
}

impl Snapshot {
    /// Record the progress deadline of `workload`, unless one is recorded.
    pub(super) fn record_deadline(&mut self, workload: &Value) {
        if self.deadline.is_none() {
            self.deadline = Some(deadline_updated(workload));
        }
    }

    /// Record the container statuses of `pods`, unless pods are recorded.
    pub(super) fn record_pods(&mut self, pods: &[Value]) {
        if self.pods.is_some() {
            return;
        }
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
                    waiting: waiting_reason(cs),
                })
                .collect();
            recorded.insert(uid.to_string(), containers);
        }
        self.pods = Some(recorded);
    }

    /// Return whether the failure `reason` that container status `cs` of
    /// `pod` reports happened after the snapshot.
    ///
    /// It did when the pod or the container is not in the snapshot, or when
    /// the container's `restartCount` has risen, so the failure comes from a
    /// run that started later. An image pull or container config error also
    /// counts when the container was not waiting for that reason at the
    /// snapshot, because the kubelet reports these when it tries to start
    /// the container. A crash of a run that was already going at the
    /// snapshot does not count, because that run may have started before
    /// this deploy changed anything.
    pub(super) fn is_current(
        &self,
        pod: &Value,
        init: bool,
        cs: &Value,
        reason: &TerminalReason,
    ) -> bool {
        let Some(pods) = &self.pods else {
            return true;
        };
        let uid = pod.pointer("/metadata/uid").and_then(Value::as_str);
        let Some(containers) = uid.and_then(|uid| pods.get(uid)) else {
            return true;
        };
        let name = container_name(cs);
        let Some(seen) = containers.iter().find(|c| c.init == init && c.name == name) else {
            return true;
        };
        if restart_count(cs) > seen.restarts {
            return true;
        }
        match reason {
            TerminalReason::ImagePull | TerminalReason::ContainerConfig => {
                waiting_reason(cs) != seen.waiting
            }
            _ => false,
        }
    }

    /// Return whether the progress deadline `workload` reports passing is
    /// the one it had passed at the snapshot. The Deployment controller
    /// updates the condition when the deadline passes again.
    pub(super) fn deadline_is_stale(&self, workload: &Value) -> bool {
        match &self.deadline {
            Some(Some(seen)) => deadline_updated(workload).as_ref() == Some(seen),
            _ => false,
        }
    }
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

/// Return the reason a container waits. The kubelet moves a failing pull
/// between `ErrImagePull` and `ImagePullBackOff` on every retry, so both
/// read as one reason.
fn waiting_reason(cs: &Value) -> Option<String> {
    let reason = cs
        .pointer("/state/waiting/reason")
        .and_then(Value::as_str)?;
    Some(match reason {
        "ErrImagePull" => "ImagePullBackOff".to_string(),
        other => other.to_string(),
    })
}
