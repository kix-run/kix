//! Map graph-streaming [`DeployEvent`]s to structured
//! tracing output.
//!
//! Every terminal verdict, prune outcome, and lifecycle transition becomes a
//! span-tagged tracing event carrying the Activation name. An object that is
//! unchanged and ready ([`is_unchanged_and_ready`]) is logged at debug level.
//! The shape mirrors the JSON log format used by the CLI so consumers
//! downstream can correlate CLI and operator logs on the same deploy.

use kix::cluster::apply::ApplyAction;
use kix::cluster::stream::{CancelReason, DeployEvent, DeployObserver, NodeDetail, Verdict};

/// Return whether a run left an object as it was and found it ready.
///
/// The operator sends no Event and writes no info line for such an object.
/// Every drift repair visits every object of the cluster, so reporting them
/// would cost one API request and one log line per object every few minutes.
/// The unchanged count in the log's plan and summary lines covers them.
pub(crate) fn is_unchanged_and_ready(verdict: &Verdict, detail: Option<&NodeDetail>) -> bool {
    matches!(
        (verdict, detail),
        (
            Verdict::Ready,
            Some(NodeDetail::Applied(
                ApplyAction::Unchanged | ApplyAction::Skipped
            ))
        )
    )
}

pub struct OperatorObserver {
    activation_name: String,
}

impl OperatorObserver {
    pub fn new(activation_name: &str) -> Self {
        Self {
            activation_name: activation_name.to_string(),
        }
    }
}

impl DeployObserver for OperatorObserver {
    fn on_event(&self, event: &DeployEvent) {
        let activation = self.activation_name.as_str();
        match event {
            DeployEvent::PlanComputed { nodes, edges } => {
                tracing::info!(
                    activation,
                    nodes = nodes.len(),
                    edges = edges.len(),
                    "Plan computed"
                );
            }
            DeployEvent::NodeStateChanged {
                node,
                kind,
                verdict,
                detail,
            } => {
                let resource = node.to_string();
                let kind_str = kind.as_str();
                match verdict {
                    Verdict::Pending => {}
                    Verdict::Running => match detail {
                        Some(NodeDetail::Applied(action)) => {
                            tracing::info!(
                                activation,
                                resource = %resource,
                                kind = kind_str,
                                action = action.as_str(),
                                "Resource applied"
                            );
                        }
                        Some(NodeDetail::SecretHydrated { keys }) => {
                            tracing::info!(
                                activation,
                                resource = %resource,
                                keys = *keys,
                                "Secret hydrated from SOPS"
                            );
                        }
                        Some(NodeDetail::ReadinessProgress(msg)) => {
                            tracing::debug!(
                                activation,
                                resource = %resource,
                                status = msg.as_str(),
                                "Readiness progress"
                            );
                        }
                        _ => {}
                    },
                    Verdict::Ready if is_unchanged_and_ready(verdict, detail.as_ref()) => {
                        tracing::debug!(
                            activation,
                            resource = %resource,
                            kind = kind_str,
                            "Resource unchanged and ready"
                        );
                    }
                    Verdict::Ready => match detail {
                        Some(NodeDetail::Replaced { fields, .. }) => {
                            tracing::warn!(
                                activation,
                                resource = %resource,
                                fields = fields.join(", ").as_str(),
                                "Resource deleted and recreated because immutable fields changed"
                            );
                        }
                        _ => {
                            tracing::info!(
                                activation,
                                resource = %resource,
                                kind = kind_str,
                                "Resource ready"
                            );
                        }
                    },
                    Verdict::Failed { message } => {
                        let (missing_keys, output) = if let Some(NodeDetail::ReadinessFailed {
                            missing_keys,
                            output,
                            ..
                        }) = detail
                        {
                            (Some(missing_keys.clone()), Some(output.join("\n")))
                        } else {
                            (None, None)
                        };
                        tracing::error!(
                            activation,
                            resource = %resource,
                            kind = kind_str,
                            message = message.as_str(),
                            missing_keys = ?missing_keys,
                            output = ?output,
                            "Node failed"
                        );
                    }
                    Verdict::Cancelled { because } => {
                        let reason = match because {
                            CancelReason::PredecessorFailed(rid) => {
                                format!("predecessor {rid} failed")
                            }
                            CancelReason::External => "external cancel".to_string(),
                        };
                        tracing::warn!(
                            activation,
                            resource = %resource,
                            reason = %reason,
                            "Node cancelled"
                        );
                    }
                    Verdict::AwaitingInput { prompt } => {
                        tracing::info!(
                            activation,
                            resource = %resource,
                            prompt = prompt.as_str(),
                            "Node awaiting input"
                        );
                    }
                    Verdict::DriftDetected { message, .. } => {
                        tracing::warn!(
                            activation,
                            resource = %resource,
                            message = message.as_str(),
                            "Drift detected"
                        );
                    }
                }
            }
            DeployEvent::CrdRediscovery => {
                tracing::info!(activation, "Re-running API discovery after CRD");
            }
            DeployEvent::PruneStart {
                count,
                resources,
                kept,
                delete,
                deletes_data,
            } => {
                let names: Vec<String> = resources.iter().map(|r| r.display_id()).collect();
                let kept: Vec<String> = kept.iter().map(|r| r.display_id()).collect();
                tracing::info!(activation, count = *count, delete = *delete, resources = ?names, kept = ?kept, "Starting prune");
                if *delete && !deletes_data.is_empty() {
                    let names: Vec<String> = deletes_data.iter().map(|r| r.display_id()).collect();
                    tracing::warn!(
                        activation,
                        "This deploy deletes data: {}.",
                        names.join(", ")
                    );
                }
            }
            DeployEvent::PruneKept { resource, reason } => {
                tracing::info!(activation, resource = %resource, "prune: {reason}");
            }
            DeployEvent::Finalized {
                activation: new,
                previous,
            } => {
                if let Some(prev) = previous {
                    tracing::info!(
                        activation,
                        new = new.as_str(),
                        old = prev.as_str(),
                        "Activation finalized"
                    );
                } else {
                    tracing::info!(
                        activation,
                        new = new.as_str(),
                        "Activation finalized (first deploy)"
                    );
                }
            }
            DeployEvent::Stopped { reason } => {
                tracing::error!(activation, reason = reason.as_str(), "Deploy stopped");
            }
            DeployEvent::Stalled {
                idle,
                in_flight,
                aborting,
            } => {
                let waiting_on = kix::cluster::watchdog::describe(*idle, in_flight);
                if *aborting {
                    tracing::error!(activation, idle_s = idle.as_secs(), %waiting_on, "Deploy stalled; giving up");
                } else {
                    tracing::warn!(activation, idle_s = idle.as_secs(), %waiting_on, "Deploy stalled");
                }
            }
            DeployEvent::Waiting {
                node,
                phase,
                since,
                status,
                budget,
                holds,
                holds_total,
            } => {
                let waiting = kix::cluster::watchdog::describe_wait(
                    node,
                    *phase,
                    *since,
                    status.as_deref(),
                    *budget,
                    holds,
                    *holds_total,
                );
                tracing::info!(activation, %waiting, "Deploy waiting");
            }
            DeployEvent::BestEffortFailed { what, message } => {
                tracing::warn!(
                    activation,
                    what = what.as_str(),
                    message = message.as_str(),
                    "Best-effort write failed"
                );
            }
            DeployEvent::FieldsNotKept { resource, fields } => {
                tracing::warn!(
                    activation,
                    resource = %resource,
                    "{}",
                    kix::cluster::kept::describe(&resource.display_id(), fields)
                );
            }
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use std::io::Write;
    use std::sync::{Arc, Mutex};

    use kix::cluster::stream::{NodeId, TransitionKind};
    use kix::manifest::types::ResourceId;
    use tracing::Level;
    use tracing::subscriber::DefaultGuard;

    use super::*;

    /// Keeps the log lines written on this thread while it lives.
    pub(crate) struct CapturedLog {
        lines: Arc<Mutex<Vec<u8>>>,
        _guard: DefaultGuard,
    }

    struct Sink(Arc<Mutex<Vec<u8>>>);

    impl Write for Sink {
        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(buf);
            Ok(buf.len())
        }

        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    impl CapturedLog {
        /// Start keeping lines at `level` and above.
        pub(crate) fn at(level: Level) -> Self {
            let lines = Arc::new(Mutex::new(Vec::new()));
            let sink = lines.clone();
            let subscriber = tracing_subscriber::fmt()
                .with_max_level(level)
                .with_ansi(false)
                .with_writer(move || Sink(sink.clone()))
                .finish();
            Self {
                lines,
                _guard: tracing::subscriber::set_default(subscriber),
            }
        }

        pub(crate) fn text(&self) -> String {
            String::from_utf8(self.lines.lock().unwrap().clone()).unwrap()
        }
    }

    /// Return the event of ConfigMap `app/web` reaching `verdict`.
    pub(crate) fn node_event(
        kind: TransitionKind,
        verdict: Verdict,
        detail: Option<NodeDetail>,
    ) -> DeployEvent {
        DeployEvent::NodeStateChanged {
            node: NodeId::Resource(ResourceId::new("", "ConfigMap", "app", "web")),
            kind,
            verdict,
            detail,
        }
    }

    /// Return the log lines at `level` and above that `event` writes.
    fn logged(level: Level, event: &DeployEvent) -> String {
        let log = CapturedLog::at(level);
        OperatorObserver::new("a-new").on_event(event);
        log.text()
    }

    /// An object the run left unchanged and found ready is logged at debug
    /// level only.
    #[test]
    fn an_unchanged_ready_object_writes_no_info_line() {
        let event = node_event(
            TransitionKind::Skip,
            Verdict::Ready,
            Some(NodeDetail::Applied(ApplyAction::Unchanged)),
        );
        assert_eq!(logged(Level::INFO, &event), "");
        let debug = logged(Level::DEBUG, &event);
        assert!(
            debug.contains("DEBUG") && debug.contains("ConfigMap/web@app"),
            "{debug}"
        );
    }

    /// An unchanged object that failed, timed out, or was cancelled is logged.
    #[test]
    fn an_unchanged_object_that_is_not_ready_is_logged() {
        for (event, level) in [
            (
                node_event(
                    TransitionKind::Skip,
                    Verdict::Failed {
                        message: "not ready after 300s".into(),
                    },
                    Some(NodeDetail::ReadinessTimeout {
                        elapsed: std::time::Duration::from_secs(300),
                        message: "not ready after 300s".into(),
                    }),
                ),
                "ERROR",
            ),
            (
                node_event(
                    TransitionKind::Skip,
                    Verdict::Cancelled {
                        because: CancelReason::External,
                    },
                    None,
                ),
                "WARN",
            ),
        ] {
            let text = logged(Level::INFO, &event);
            assert!(
                text.contains(level) && text.contains("ConfigMap/web@app"),
                "{text}"
            );
        }
    }

    /// An object the run wrote or deleted is logged when it is done.
    #[test]
    fn a_changed_object_is_logged() {
        for (kind, detail) in [
            (
                TransitionKind::Apply,
                Some(NodeDetail::Applied(ApplyAction::Created)),
            ),
            (
                TransitionKind::Apply,
                Some(NodeDetail::Applied(ApplyAction::Configured)),
            ),
            (TransitionKind::Delete, None),
        ] {
            let text = logged(Level::INFO, &node_event(kind, Verdict::Ready, detail));
            assert!(
                text.contains("INFO") && text.contains("ConfigMap/web@app"),
                "{text}"
            );
        }
    }
}
