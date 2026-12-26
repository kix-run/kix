//! Engine tests: `run_deploy` against the scripted fake without a cluster,
//! using a paused clock. Every run is wrapped in a one-hour virtual timeout so
//! a parked engine fails immediately instead of hanging the suite.

use super::*;
use crate::cluster::apply::ReplaceReason;
use crate::cluster::ops::scripted::{
    ApplyFailure, Behaviour, Call, Gate, NodeScript, Ready, ScriptedOps,
};
use crate::cluster::stream::{InFlight, NullObserver};
use crate::manifest::fixed::{FixedChange, Owned};
use serde_json::Value;
use serde_json::json;
use std::sync::Mutex;
use tokio::time::Instant;

fn secs(n: u64) -> Duration {
    Duration::from_secs(n)
}

/// Return the id of the manifest [`m`] builds.
fn rid(kind: &str, name: &str) -> ResourceId {
    ResourceId::from_value(&m(kind, name, &[]))
}

/// Build a manifest with identity hash `h_<name>` and dependencies `deps`.
fn m(kind: &str, name: &str, deps: &[&str]) -> Value {
    let mut annotations = serde_json::Map::new();
    annotations.insert(keys::IDENTITY_HASH.into(), json!(format!("h_{name}")));
    if !deps.is_empty() {
        let deps: Vec<String> = deps.iter().map(|d| format!("h_{d}")).collect();
        annotations.insert(keys::DEPENDS_ON.into(), json!(deps.join(",")));
    }
    let mut metadata = json!({ "name": name, "annotations": annotations });
    if kind != "CustomResourceDefinition" {
        metadata["namespace"] = json!("default");
    }
    let api_version = match kind {
        "Job" => "batch/v1",
        "CustomResourceDefinition" => "apiextensions.k8s.io/v1",
        lifecycle::PACKAGE_INSTANCE_KIND | lifecycle::RECORD_KIND => keys::API_VERSION,
        _ => "v1",
    };
    json!({ "apiVersion": api_version, "kind": kind, "metadata": metadata })
}

/// Build a manifest carrying the `kix.run/rerun` annotation.
fn rerun_m(kind: &str, name: &str, deps: &[&str]) -> Value {
    let mut v = m(kind, name, deps);
    v["metadata"]["annotations"][keys::RERUN] = json!("on-change");
    v
}

/// Build a live Job object in a failed or succeeded state.
fn live_job(failed: bool) -> Value {
    live_job_named("probe", failed)
}

fn live_job_named(name: &str, failed: bool) -> Value {
    json!({
        "apiVersion": "batch/v1",
        "kind": "Job",
        "metadata": {
            "name": name,
            "namespace": "default",
            "labels": { "app.kubernetes.io/managed-by": "kix" },
        },
        "spec": { "backoffLimit": 0 },
        "status": if failed { json!({ "failed": 1 }) } else { json!({ "succeeded": 1 }) },
    })
}

fn plan_of(manifests: &[Value]) -> DeployPlan {
    plan_with_skips(manifests, &[])
}

/// Build a plan from `manifests`, marking the named resources as `Skip`.
fn plan_with_skips(manifests: &[Value], skip: &[&str]) -> DeployPlan {
    let graph = ResourceGraph::from_manifests(manifests).unwrap();
    let changes: Vec<ChangeAction> = manifests
        .iter()
        .map(|m| {
            let rid = ResourceId::from_value(m);
            if skip.contains(&rid.name.as_str()) {
                ChangeAction::Skip(rid)
            } else {
                // A deployed object whose rerun hash Kix has no record of.
                let deployed = crate::cluster::apply::Deployed::rerun_hash(None);
                crate::cluster::apply::changed(m, deployed, false)
            }
        })
        .collect();
    DeployPlan::from_graph_and_changes(&graph, &changes).unwrap()
}

fn config(stall: StallPolicy) -> SchedulerConfig {
    SchedulerConfig {
        timeout: secs(300),
        on_error: OnErrorPolicy::Continue,
        cancel: CancelToken::new(),
        concurrency: CONCURRENCY,
        stall,
        check_unchanged: true,
        names_flags: true,
    }
}

fn quiet_watchdog() -> StallPolicy {
    StallPolicy::off()
}

#[derive(Default)]
struct Recorder(Mutex<Vec<DeployEvent>>);

impl DeployObserver for Recorder {
    fn on_event(&self, event: &DeployEvent) {
        self.0.lock().unwrap().push(event.clone());
    }
}

impl Recorder {
    fn stalls(&self) -> Vec<(Duration, Vec<InFlight>, bool)> {
        self.0
            .lock()
            .unwrap()
            .iter()
            .filter_map(|e| match e {
                DeployEvent::Stalled {
                    idle,
                    in_flight,
                    aborting,
                } => Some((*idle, in_flight.clone(), *aborting)),
                _ => None,
            })
            .collect()
    }

    fn prune_starts(&self) -> Vec<(usize, Vec<ResourceId>, Vec<ResourceId>, bool)> {
        self.0
            .lock()
            .unwrap()
            .iter()
            .filter_map(|e| match e {
                DeployEvent::PruneStart {
                    count,
                    resources,
                    kept,
                    delete,
                    ..
                } => Some((*count, resources.clone(), kept.clone(), *delete)),
                _ => None,
            })
            .collect()
    }

    fn best_effort_failures(&self) -> Vec<String> {
        self.0
            .lock()
            .unwrap()
            .iter()
            .filter_map(|e| match e {
                DeployEvent::BestEffortFailed { what, message } => {
                    Some(format!("{what}: {message}"))
                }
                _ => None,
            })
            .collect()
    }

    fn stopped(&self) -> Option<String> {
        self.0.lock().unwrap().iter().find_map(|e| match e {
            DeployEvent::Stopped { reason } => Some(reason.clone()),
            _ => None,
        })
    }

    /// Return every `Waiting` event as `(node, holds, holds_total)`.
    fn waits(&self) -> Vec<(NodeId, Vec<NodeId>, usize)> {
        self.0
            .lock()
            .unwrap()
            .iter()
            .filter_map(|e| match e {
                DeployEvent::Waiting {
                    node,
                    holds,
                    holds_total,
                    ..
                } => Some((node.clone(), holds.clone(), *holds_total)),
                _ => None,
            })
            .collect()
    }

    /// Return terminal verdicts per node in emission order.
    fn terminals(&self) -> Vec<(NodeId, Verdict)> {
        self.0
            .lock()
            .unwrap()
            .iter()
            .filter_map(|e| match e {
                DeployEvent::NodeStateChanged { node, verdict, .. } if verdict.is_terminal() => {
                    Some((node.clone(), verdict.clone()))
                }
                _ => None,
            })
            .collect()
    }

    fn terminal_count(&self, node: &NodeId) -> usize {
        self.terminals().iter().filter(|(n, _)| n == node).count()
    }
}

/// Run the engine with a virtual timeout so any deadlock fails immediately.
async fn run(
    ops: &Arc<ScriptedOps>,
    plan: DeployPlan,
    config: &SchedulerConfig,
    observer: Arc<dyn DeployObserver>,
) -> Result<DeployResult, DeployError> {
    tokio::time::timeout(
        secs(3600),
        run_scripted(
            ops.clone(),
            plan,
            &[],
            &[],
            Ending::Finalize(PrunePolicy::WarnOnly),
            config,
            observer,
        ),
    )
    .await
    .expect("engine parked: nothing runnable for an hour of virtual time")
}

/// Run the engine with orphans to prune.
async fn run_with_orphans(
    ops: &Arc<ScriptedOps>,
    plan: DeployPlan,
    orphans: &[ResourceId],
    old_manifests: &[Value],
    prune: PrunePolicy,
    config: &SchedulerConfig,
    observer: Arc<dyn DeployObserver>,
) -> Result<DeployResult, DeployError> {
    tokio::time::timeout(
        secs(3600),
        run_scripted(
            ops.clone(),
            plan,
            orphans,
            old_manifests,
            Ending::Finalize(prune),
            config,
            observer,
        ),
    )
    .await
    .expect("engine parked: nothing runnable for an hour of virtual time")
}

fn total(r: &DeployResult) -> usize {
    r.created + r.configured + r.unchanged + r.failed + r.cancelled
}

/// Slow applies can fill the concurrency cap without blocking a completed
/// CRD's discovery refresh or its dependent.
#[tokio::test(start_paused = true)]
async fn crd_barrier_does_not_park_running_nodes() {
    let mut manifests: Vec<Value> = (0..64)
        .map(|i| m("Deployment", &format!("d{i}"), &[]))
        .collect();
    manifests.push(m("CustomResourceDefinition", "widgets", &[]));
    manifests.push(m("Widget", "w", &["widgets"]));
    let ops = Arc::new(ScriptedOps::new());
    ops.default_node(
        NodeScript::default().apply(Behaviour::After(secs(5), Ok(ApplyAction::Created))),
    );
    ops.script(
        rid("CustomResourceDefinition", "widgets"),
        NodeScript::default(),
    );
    ops.script(rid("Widget", "w"), NodeScript::default());
    ops.default_rediscover(Behaviour::After(secs(1), Ok(())));
    let mut cfg = config(quiet_watchdog());
    cfg.concurrency = 100;

    let start = Instant::now();
    let result = run(&ops, plan_of(&manifests), &cfg, Arc::new(NullObserver))
        .await
        .unwrap();

    assert_eq!(result.created, 66);
    assert_eq!(start.elapsed(), secs(5), "slow applies bound the run");
    let w = rid("Widget", "w");
    let rediscover_end = ops.time_of(|c| *c == Call::RediscoverEnd).unwrap();
    let w_start = ops.time_of(|c| *c == Call::ApplyStart(w.clone())).unwrap();
    assert_eq!(rediscover_end, secs(1));
    assert!(w_start >= rediscover_end, "dependent waits for the refresh");
    assert!(
        w_start < secs(5),
        "dependent does not wait for unrelated slow nodes"
    );
    assert_eq!(
        ops.calls()
            .iter()
            .filter(|c| **c == Call::RediscoverStart)
            .count(),
        1
    );
}

/// A failed discovery refresh stops the run before its dependent is
/// applied; nodes already in flight finish.
#[tokio::test(start_paused = true)]
async fn rediscovery_failure_stops_the_run() {
    let manifests = vec![
        m("CustomResourceDefinition", "widgets", &[]),
        m("Widget", "w", &["widgets"]),
        m("Deployment", "slow", &[]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "slow"),
        NodeScript::default().apply(Behaviour::After(secs(3), Ok(ApplyAction::Created))),
    );
    ops.rediscover_next(Behaviour::Now(Err("aggregated discovery 503".into())));
    let rec = Arc::new(Recorder::default());
    let cfg = config(quiet_watchdog());

    let err = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap_err();

    match err {
        DeployError::DiscoveryFailed { message, partial } => {
            assert!(message.contains("503"), "{message}");
            assert_eq!(partial.created, 2, "crd and the slow node finished");
        }
        other => panic!("expected DiscoveryFailed, got {other}"),
    }
    let w = rid("Widget", "w");
    assert!(ops.time_of(|c| *c == Call::ApplyStart(w.clone())).is_none());
    assert!(rec.stopped().unwrap().contains("rediscovery failed"));
}

/// A hung apply is named within the warning bound and the
/// run is cancelled at the abort bound.
#[tokio::test(start_paused = true)]
async fn hung_apply_is_reported_then_aborted() {
    let manifests = vec![m("Deployment", "stuck", &[]), m("ConfigMap", "cm", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "stuck"),
        NodeScript::default().apply(Behaviour::Hang),
    );
    let rec = Arc::new(Recorder::default());
    let cfg = config(StallPolicy {
        warn_after: secs(30),
        abort_after: Some(secs(120)),
    });

    let start = Instant::now();
    let err = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap_err();

    let DeployError::Cancelled { reason, partial } = err else {
        panic!("expected Cancelled, got {err}");
    };
    assert!(reason.starts_with("no progress for 120s"), "{reason}");
    assert!(
        reason.contains("Deployment/stuck@default (apply, 12"),
        "{reason}"
    );
    assert_eq!(
        partial.created, 1,
        "the ConfigMap finished before the stall"
    );
    assert!(start.elapsed() >= secs(120) && start.elapsed() < secs(126));

    let stalls = rec.stalls();
    assert_eq!(
        stalls.len(),
        4,
        "warn at 30, 60, 90, abort at 120: {stalls:?}"
    );
    for (i, (idle, in_flight, aborting)) in stalls.iter().enumerate() {
        let expected = secs(30 * (i as u64 + 1));
        assert!(
            *idle >= expected && *idle < expected + secs(6),
            "stall {i} idle {idle:?}, expected about {expected:?}"
        );
        assert_eq!(*aborting, i == 3);
        assert_eq!(in_flight.len(), 1);
        assert_eq!(
            in_flight[0].node,
            NodeId::Resource(rid("Deployment", "stuck"))
        );
        assert_eq!(in_flight[0].phase, Phase::Apply);
    }
    assert_eq!(rec.stopped().as_deref(), Some(reason.as_str()));
    // The hung node gets a verdict: Cancelled, exactly once.
    let stuck = NodeId::Resource(rid("Deployment", "stuck"));
    assert_eq!(rec.terminal_count(&stuck), 1);
    assert_eq!(partial.cancelled, 1);
}

/// A hung node's `Waiting` events name the direct dependents that have work
/// to do and count every such node behind it. An unchanged dependent is
/// neither named nor counted, but the nodes behind it are.
#[tokio::test(start_paused = true)]
async fn a_hung_node_reports_what_it_holds_up() {
    let manifests = vec![
        m("CustomResourceDefinition", "foos", &[]),
        m("Deployment", "operator", &["foos"]),
        m("Service", "operator-api", &["operator"]),
        m("ConfigMap", "unchanged", &["foos"]),
        m("Secret", "behind", &["unchanged"]),
        m("ConfigMap", "cm", &[]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("CustomResourceDefinition", "foos"),
        NodeScript::default().apply(Behaviour::Hang),
    );
    let rec = Arc::new(Recorder::default());
    let cfg = config(StallPolicy {
        warn_after: secs(30),
        abort_after: Some(secs(60)),
    });

    let plan = plan_with_skips(&manifests, &["unchanged"]);
    let err = run(&ops, plan, &cfg, rec.clone()).await.unwrap_err();
    assert!(matches!(err, DeployError::Cancelled { .. }), "{err}");

    let waits = rec.waits();
    let crd = NodeId::Resource(rid("CustomResourceDefinition", "foos"));
    assert!(
        waits.iter().all(|(node, _, _)| *node == crd),
        "only the hung node waits: {waits:?}"
    );
    assert_eq!(
        waits.first(),
        Some(&(
            crd,
            vec![NodeId::Resource(rid("Deployment", "operator"))],
            3
        )),
        "{waits:?}"
    );
}

/// A slow but healthy rollout reports progress often enough to keep the
/// watchdog quiet.
#[tokio::test(start_paused = true)]
async fn readiness_progress_keeps_the_watchdog_quiet() {
    let manifests = vec![m("StatefulSet", "db", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("StatefulSet", "db"),
        NodeScript::default().ready(Behaviour::Now(Ready::Heartbeat {
            every: secs(2),
            count: 150,
            then: Box::new(Ready::Ready),
        })),
    );
    let rec = Arc::new(Recorder::default());
    let cfg = config(StallPolicy {
        warn_after: secs(30),
        abort_after: Some(secs(120)),
    });

    let start = Instant::now();
    let result = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap();

    assert_eq!(result.created, 1);
    assert_eq!(start.elapsed(), secs(300));
    assert!(rec.stalls().is_empty(), "{:?}", rec.stalls());
}

/// Cancellation with every node hung returns promptly and aborts
/// the in-flight tasks (they never complete once released), and gives
/// every node a verdict: the in-flight ones Cancelled, the pending
/// dependent Cancelled.
#[tokio::test(start_paused = true)]
async fn cancel_terminates_promptly_and_accounts_for_everything() {
    let manifests = vec![
        m("Deployment", "a", &[]),
        m("Deployment", "b", &[]),
        m("Deployment", "c", &["a"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    let gate = Gate::new();
    ops.default_node(
        NodeScript::default().apply(Behaviour::Gate(gate.clone(), Ok(ApplyAction::Created))),
    );
    let cfg = config(quiet_watchdog());
    let token = cfg.cancel.clone();
    tokio::spawn(async move {
        tokio::time::sleep(secs(1)).await;
        token.cancel_with_reason("interrupted");
    });
    let rec = Arc::new(Recorder::default());

    let start = Instant::now();
    let err = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap_err();

    let DeployError::Cancelled { reason, partial } = err else {
        panic!("expected Cancelled, got {err}");
    };
    assert_eq!(reason, "interrupted");
    assert_eq!(start.elapsed(), secs(1));
    assert_eq!(rec.stopped().as_deref(), Some("interrupted"));
    assert_eq!(
        partial.cancelled, 3,
        "a and b in flight, c pending: {partial:?}"
    );
    for name in ["a", "b", "c"] {
        assert_eq!(
            rec.terminal_count(&NodeId::Resource(rid("Deployment", name))),
            1
        );
    }
    // Opening the gate now must not complete anything: the tasks were
    // aborted, not left running.
    gate.open();
    tokio::time::sleep(secs(1)).await;
    assert!(
        !ops.calls().iter().any(|c| matches!(c, Call::ApplyEnd(_))),
        "an aborted apply completed after the run returned"
    );
    // A run that stopped writes nothing more.
    assert!(
        !ops.calls()
            .iter()
            .any(|c| matches!(c, Call::Finalize { .. } | Call::Delete(_)))
    );
}

/// Cancel while a node is in readiness: the node reports Cancelled, its
/// dependent is Cancelled, and nothing after the loop runs (no prune, no
/// finalize), even though the loop may exit on its own.
#[tokio::test(start_paused = true)]
async fn cancel_during_readiness_never_reaches_prune_or_finalize() {
    let manifests = vec![m("Deployment", "a", &[]), m("Deployment", "b", &["a"])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "a"),
        NodeScript::default().ready(Behaviour::Now(Ready::Heartbeat {
            every: secs(2),
            count: 100,
            then: Box::new(Ready::Ready),
        })),
    );
    let cfg = config(quiet_watchdog());
    let prune = PrunePolicy::Delete;
    let token = cfg.cancel.clone();
    tokio::spawn(async move {
        tokio::time::sleep(secs(5)).await;
        token.cancel();
    });
    let rec = Arc::new(Recorder::default());
    let orphans = [rid("ConfigMap", "old")];
    let old = [m("ConfigMap", "old", &[])];

    let err = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        prune,
        &cfg,
        rec.clone(),
    )
    .await
    .unwrap_err();

    assert!(matches!(err, DeployError::Cancelled { .. }), "{err}");
    let calls = ops.calls();
    assert!(
        !calls
            .iter()
            .any(|c| matches!(c, Call::Delete(_) | Call::Finalize { .. }))
    );
    // But it does mark the record Failed, which is the whole point: this
    // run applied part of its closure and nothing else will say so.
    assert!(
        calls.iter().any(|c| matches!(c, Call::Abort { .. })),
        "a cancelled run must abort the activation: {calls:?}",
    );
    assert_eq!(
        rec.terminal_count(&NodeId::Resource(rid("Deployment", "a"))),
        1
    );
    assert_eq!(
        rec.terminal_count(&NodeId::Resource(rid("Deployment", "b"))),
        1
    );
}

/// A run that stops because a node failed under `OnErrorPolicy::Stop`
/// marks the activation record as `Failed` so the next deploy can
/// reconcile what was applied.
#[tokio::test(start_paused = true)]
async fn a_failed_node_under_stop_aborts_the_activation() {
    let manifests = vec![m("Deployment", "a", &[]), m("Deployment", "b", &["a"])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "a"),
        NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::Other("boom".into())))),
    );
    let mut cfg = config(quiet_watchdog());
    cfg.on_error = OnErrorPolicy::Stop;
    let rec = Arc::new(Recorder::default());

    let err = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap_err();

    assert!(matches!(err, DeployError::NodesFailed { .. }), "{err}");
    let calls = ops.calls();
    assert!(
        calls.iter().any(|c| matches!(c, Call::Abort { .. })),
        "a halted run must abort the activation: {calls:?}",
    );
    assert!(
        !calls.iter().any(|c| matches!(c, Call::Finalize { .. })),
        "and must not also finalize: {calls:?}",
    );
    assert!(
        first(&calls, |c| *c == Call::WriteApplied)
            < first(&calls, |c| matches!(c, Call::Abort { .. })),
        "a halted run writes what it applied before it aborts: {calls:?}",
    );
}

/// Return the position of the first call that `matches`, or the end.
fn first(calls: &[Call], matches: impl Fn(&Call) -> bool) -> usize {
    calls.iter().position(matches).unwrap_or(calls.len())
}

/// A run under `--on-error=continue` that leaves nodes never attempted
/// must not finalize. The record would land Degraded, and Degraded is a
/// current state: the next deploy of the same closure would then skip
/// every node this one never ran.
#[tokio::test(start_paused = true)]
async fn a_run_with_cancelled_nodes_aborts_instead_of_finalizing() {
    let manifests = vec![m("Deployment", "a", &[]), m("Deployment", "b", &["a"])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "a"),
        NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::Other("boom".into())))),
    );
    let mut cfg = config(quiet_watchdog());
    cfg.on_error = OnErrorPolicy::Continue;
    let prune = PrunePolicy::Delete;
    let rec = Arc::new(Recorder::default());

    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &[rid("ConfigMap", "old")],
        &[m("ConfigMap", "old", &[])],
        prune,
        &cfg,
        rec.clone(),
    )
    .await
    .unwrap();
    assert!(result.cancelled > 0, "b should have been cancelled");

    let calls = ops.calls();
    assert!(
        calls.iter().any(|c| matches!(c, Call::Abort { .. })),
        "an incomplete run must abort: {calls:?}",
    );
    assert!(
        !calls.iter().any(|c| matches!(c, Call::Finalize { .. })),
        "and must not finalize, which would supersede a still-running activation: {calls:?}",
    );
    // And it must not prune. The previous activation stays Active, so its
    // orphans are objects the cluster still depends on.
    assert!(
        !calls.iter().any(|c| matches!(c, Call::Delete(_))),
        "an incomplete run must not prune the still-current closure: {calls:?}",
    );
}

/// A dry run tries the dependents of a refused node, since nothing a dry
/// run writes persists: every refusal shows, not only the first.
#[tokio::test(start_paused = true)]
async fn a_dry_run_tries_the_dependents_of_a_refused_node() {
    let manifests = vec![m("Deployment", "a", &[]), m("Deployment", "b", &["a"])];
    let ops = Arc::new(ScriptedOps::new());
    ops.set_dry_run(true);
    ops.script(
        rid("Deployment", "a"),
        NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::Other("boom".into())))),
    );
    let mut cfg = config(quiet_watchdog());
    cfg.on_error = OnErrorPolicy::Continue;
    let rec = Arc::new(Recorder::default());

    let result = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap();
    assert_eq!((result.failed, result.cancelled), (1, 0));
    assert!(
        ops.calls()
            .contains(&Call::ApplyEnd(rid("Deployment", "b"))),
        "b was not tried: {:?}",
        ops.calls()
    );
}

/// A run where everything was attempted and some failed IS a current
/// state, so it finalizes (Degraded) rather than aborting.
#[tokio::test(start_paused = true)]
async fn a_run_that_attempted_everything_still_finalizes() {
    // Two independent nodes: one fails, the other applies. Nothing is
    // cancelled, so the closure is as applied as it can be.
    let manifests = vec![m("Deployment", "a", &[]), m("Deployment", "b", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "a"),
        NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::Other("boom".into())))),
    );
    let mut cfg = config(quiet_watchdog());
    cfg.on_error = OnErrorPolicy::Continue;
    let rec = Arc::new(Recorder::default());

    let result = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap();
    assert_eq!(result.cancelled, 0);
    assert_eq!(result.failed, 1);

    let calls = ops.calls();
    assert!(
        calls.iter().any(|c| matches!(
            c,
            Call::Finalize {
                had_failures: true,
                ..
            }
        )),
        "expected a Degraded finalize: {calls:?}",
    );
    assert!(!calls.iter().any(|c| matches!(c, Call::Abort { .. })));
    let last_apply = calls
        .iter()
        .rposition(|c| matches!(c, Call::ApplyEnd(_)))
        .unwrap();
    let written = first(&calls, |c| *c == Call::WriteApplied);
    assert!(
        last_apply < written && written < first(&calls, |c| matches!(c, Call::Finalize { .. })),
        "the applied hashes are written after the nodes and before the finalize: {calls:?}",
    );
}

/// Run the plan of `manifests`, with `skip` unchanged, as a deploy with
/// `--only` ([`Ending::Partial`]), with `orphans` passed as a whole build's
/// run would pass them.
async fn run_partial(
    ops: &Arc<ScriptedOps>,
    manifests: &[Value],
    skip: &[&str],
    orphans: &[ResourceId],
) -> Result<DeployResult, DeployError> {
    let mut cfg = config(quiet_watchdog());
    cfg.on_error = OnErrorPolicy::Continue;
    tokio::time::timeout(
        secs(3600),
        run_scripted(
            ops.clone(),
            plan_with_skips(manifests, skip),
            orphans,
            manifests,
            Ending::Partial,
            &cfg,
            Arc::new(NullObserver),
        ),
    )
    .await
    .expect("engine parked")
}

/// A deploy with `--only` that applies its part ends by marking the record
/// partly deployed. It stamps no unchanged object, deletes nothing, and
/// does not finalize or abort.
#[tokio::test(start_paused = true)]
async fn a_partial_run_marks_the_record_and_nothing_else() {
    let manifests = vec![m("Deployment", "a", &[]), m("ConfigMap", "b", &["a"])];
    let ops = Arc::new(ScriptedOps::new());
    let result = run_partial(&ops, &manifests, &["b"], &[rid("ConfigMap", "gone")])
        .await
        .unwrap();
    assert_eq!((result.failed, result.cancelled, result.pruned), (0, 0, 0));
    let calls = ops.calls();
    assert!(calls.contains(&Call::EndPartial), "{calls:?}");
    assert!(
        first(&calls, |c| *c == Call::WriteApplied) < first(&calls, |c| *c == Call::EndPartial),
        "{calls:?}"
    );
    assert!(
        !calls.iter().any(|c| matches!(
            c,
            Call::Finalize { .. } | Call::Abort { .. } | Call::Migrate(_) | Call::Delete(_)
        )),
        "{calls:?}"
    );
}

/// A deploy with `--only` whose object fails marks the record Failed with
/// the failure, as a run of the whole build that stops does.
#[tokio::test(start_paused = true)]
async fn a_partial_run_with_a_failure_aborts() {
    let manifests = vec![m("Deployment", "a", &[]), m("Deployment", "b", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "a"),
        NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::Other("boom".into())))),
    );
    let result = run_partial(&ops, &manifests, &[], &[]).await.unwrap();
    assert_eq!(result.failed, 1);
    let calls = ops.calls();
    assert!(
        calls.iter().any(|c| matches!(c, Call::Abort { .. })),
        "{calls:?}"
    );
    assert!(!calls.contains(&Call::EndPartial), "{calls:?}");
    assert!(
        !calls.iter().any(|c| matches!(c, Call::Finalize { .. })),
        "{calls:?}"
    );
}

/// A record that cannot be marked partly deployed fails the run, as a
/// failed finalize does.
#[tokio::test(start_paused = true)]
async fn a_partial_run_whose_record_cannot_be_marked_fails() {
    let manifests = vec![m("Deployment", "a", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.end_partial_behaviour(Behaviour::Now(Err("refused".into())));
    let err = run_partial(&ops, &manifests, &[], &[]).await.unwrap_err();
    assert!(
        matches!(&err, DeployError::FinalizeFailed { message, .. } if message == "refused"),
        "{err}"
    );
}

/// A run that finishes never aborts. Finalize and abort are the two ends
/// of the same lifecycle and exactly one of them happens.
#[tokio::test(start_paused = true)]
async fn a_clean_run_finalizes_and_never_aborts() {
    let manifests = vec![m("Deployment", "a", &[]), m("Deployment", "b", &["a"])];
    let ops = Arc::new(ScriptedOps::new());
    let cfg = config(quiet_watchdog());
    let rec = Arc::new(Recorder::default());

    run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap();

    let calls = ops.calls();
    assert!(calls.iter().any(|c| matches!(c, Call::Finalize { .. })));
    assert!(
        !calls.iter().any(|c| matches!(c, Call::Abort { .. })),
        "a clean run must not abort: {calls:?}",
    );
}

/// A run whose nodes all end unchanged, and that keeps an orphan, still
/// finalizes, so the record's kept-orphans revision names the orphan.
#[tokio::test(start_paused = true)]
async fn a_run_that_changes_nothing_finalizes_with_its_orphans() {
    let manifests = vec![m("ConfigMap", "a", &[]), m("ConfigMap", "b", &["a"])];
    let orphan = m("ConfigMap", "gone", &[]);
    let ops = Arc::new(ScriptedOps::new());
    let cfg = config(quiet_watchdog());
    let rec = Arc::new(Recorder::default());

    let result = run_with_orphans(
        &ops,
        plan_with_skips(&manifests, &["a", "b"]),
        &[ResourceId::from_value(&orphan)],
        &[orphan],
        PrunePolicy::WarnOnly,
        &cfg,
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(
        (result.created, result.configured, result.unchanged),
        (0, 0, 2),
        "{result:?}"
    );

    let calls = ops.calls();
    assert!(
        calls.contains(&Call::Finalize {
            had_failures: false,
            orphans_left: true,
        }),
        "a run that keeps an orphan must finalize: {calls:?}",
    );
    assert!(!calls.iter().any(|c| matches!(c, Call::Abort { .. })));
}

/// Under `--prune-first` the orphans are deleted, and gone, before the
/// first apply, and the run still finalizes with nothing left over.
#[tokio::test(start_paused = true)]
async fn prune_first_deletes_the_orphans_before_the_first_apply() {
    let manifests = vec![m("Deployment", "new", &[])];
    let orphan = m("Deployment", "old", &[]);
    let ops = Arc::new(ScriptedOps::new());
    let cfg = config(quiet_watchdog());
    let rec = Arc::new(Recorder::default());

    let result = tokio::time::timeout(
        secs(3600),
        run_scripted(
            ops.clone(),
            plan_of(&manifests),
            &[ResourceId::from_value(&orphan)],
            std::slice::from_ref(&orphan),
            Ending::PruneFirst,
            &cfg,
            rec.clone(),
        ),
    )
    .await
    .expect("engine parked")
    .unwrap();
    assert_eq!((result.created, result.pruned), (1, 1), "{result:?}");

    let calls = ops.calls();
    let old = rid("Deployment", "old");
    let gone = first(&calls, |c| *c == Call::WaitGone(old.clone()));
    let applied = first(&calls, |c| matches!(c, Call::ApplyStart(_)));
    assert!(
        gone < applied,
        "the orphan must be gone before any apply: {calls:?}"
    );
    assert!(
        calls.contains(&Call::Finalize {
            had_failures: false,
            orphans_left: false,
        }),
        "{calls:?}"
    );
}

/// A record that cannot be begun stops the run before any node is
/// applied, and the run does not abort a record it never began.
#[tokio::test(start_paused = true)]
async fn a_failed_begin_stops_the_run_before_any_node() {
    let manifests = vec![m("Deployment", "a", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.begin_behaviour(Behaviour::Now(Err("records under a retired group".into())));
    let rec = Arc::new(Recorder::default());

    let err = run(
        &ops,
        plan_of(&manifests),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap_err();

    assert!(
        matches!(
            err,
            DeployError::BeginFailed {
                record: RecordStart::NotStarted,
                ..
            }
        ),
        "{err}"
    );
    assert!(
        err.to_string().contains("records under a retired group"),
        "{err}"
    );
    assert_eq!(ops.calls(), vec![Call::Begin]);
    assert!(rec.stopped().is_some());
}

/// A begin that does not answer in time stops the run before any node, so
/// no object is applied without the revisions that name it.
#[tokio::test(start_paused = true)]
async fn a_begin_that_does_not_answer_stops_the_run_before_any_node() {
    let manifests = vec![m("Deployment", "a", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.begin_behaviour(Behaviour::Hang);
    let rec = Arc::new(Recorder::default());

    let err = run(
        &ops,
        plan_of(&manifests),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap_err();

    // The start may still land after the timeout, so the run cannot say
    // the record was not started.
    assert!(
        matches!(
            err,
            DeployError::BeginFailed {
                record: RecordStart::Unknown,
                ..
            }
        ),
        "{err}"
    );
    assert_eq!(ops.calls(), vec![Call::Begin]);
    assert!(rec.best_effort_failures().is_empty());
}

/// An abort that will not go through is reported, not fatal. The run has
/// already ended; the error it ends with must still be the real one.
#[tokio::test(start_paused = true)]
async fn a_failing_abort_is_reported_and_does_not_change_the_error() {
    let manifests = vec![m("Deployment", "a", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "a"),
        NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::Other("boom".into())))),
    );
    ops.abort_behaviour(Behaviour::Now(Err("no answer from the apiserver".into())));
    let mut cfg = config(quiet_watchdog());
    cfg.on_error = OnErrorPolicy::Stop;
    let rec = Arc::new(Recorder::default());

    let err = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap_err();

    assert!(matches!(err, DeployError::NodesFailed { .. }), "{err}");
    assert!(
        rec.best_effort_failures()
            .iter()
            .any(|line| line.starts_with("activation abort:")),
        "the failed abort should be reported as best-effort",
    );
}

/// A checkpoint write that never answers does not park nodes or hold the
/// run open.
#[tokio::test(start_paused = true)]
async fn hung_checkpoint_does_not_hold_the_run() {
    let manifests: Vec<Value> = (0..40)
        .map(|i| m("ConfigMap", &format!("cm{i}"), &[]))
        .collect();
    let ops = Arc::new(ScriptedOps::new());
    // 16 nodes finish at 1s (that spawns the first checkpoint, which
    // hangs), 16 more at 2s, the last 8 at 3s.
    for i in 0..40 {
        ops.script(
            rid("ConfigMap", &format!("cm{i}")),
            NodeScript::default()
                .apply(Behaviour::After(secs(1 + i / 16), Ok(ApplyAction::Created))),
        );
    }
    ops.checkpoint_behaviour(Behaviour::Hang);
    let rec = Arc::new(Recorder::default());
    let cfg = config(quiet_watchdog());

    let start = Instant::now();
    let result = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap();

    assert_eq!(result.created, 40);
    let mid_run = ops
        .calls()
        .iter()
        .filter(|c| {
            matches!(
                c,
                Call::Checkpoint {
                    finalizing: false,
                    ..
                }
            )
        })
        .count();
    assert_eq!(mid_run, 1, "one checkpoint in flight at most, and it hung");
    // Nodes kept finishing (t=2s, t=3s) while the checkpoint hung; only
    // the final inline checkpoint costs its bounded timeout.
    let last_apply = ops
        .log()
        .iter()
        .filter(|l| matches!(l.call, Call::ApplyEnd(_)))
        .map(|l| l.at)
        .max()
        .unwrap();
    assert_eq!(last_apply, secs(3));
    assert_eq!(start.elapsed(), secs(3) + INLINE_BEST_EFFORT_TIMEOUT);
    let failures = rec.best_effort_failures();
    assert_eq!(failures.len(), 1, "{failures:?}");
    assert!(failures[0].starts_with("activation checkpoint: no answer within"));
}

/// Admission streams: a slot freed by one fast node is refilled at once,
/// not when the whole batch drains.
#[tokio::test(start_paused = true)]
async fn admission_refills_a_slot_as_soon_as_it_frees() {
    let manifests: Vec<Value> = (0..65)
        .map(|i| m("ConfigMap", &format!("cm{i:02}"), &[]))
        .collect();
    let ops = Arc::new(ScriptedOps::new());
    ops.default_node(
        NodeScript::default().apply(Behaviour::After(secs(10), Ok(ApplyAction::Created))),
    );
    // Admission is in sorted order, so cm00 is in the first batch.
    ops.script(
        rid("ConfigMap", "cm00"),
        NodeScript::default().apply(Behaviour::After(secs(1), Ok(ApplyAction::Created))),
    );
    let cfg = config(quiet_watchdog());

    let start = Instant::now();
    let result = run(&ops, plan_of(&manifests), &cfg, Arc::new(NullObserver))
        .await
        .unwrap();

    assert_eq!(result.created, 65);
    let last = rid("ConfigMap", "cm64");
    assert_eq!(
        ops.time_of(|c| *c == Call::ApplyStart(last.clone())),
        Some(secs(1)),
        "the 65th node starts when the fast node frees its slot"
    );
    assert_eq!(start.elapsed(), secs(11));
}

/// Peak concurrency reaches the configured cap without exceeding it.
#[tokio::test(start_paused = true)]
async fn concurrency_never_exceeds_the_cap() {
    let manifests: Vec<Value> = (0..200)
        .map(|i| m("ConfigMap", &format!("cm{i}"), &[]))
        .collect();
    let ops = Arc::new(ScriptedOps::new());
    ops.default_node(
        NodeScript::default().apply(Behaviour::After(secs(1), Ok(ApplyAction::Created))),
    );
    let cfg = config(quiet_watchdog());

    let start = Instant::now();
    let result = run(&ops, plan_of(&manifests), &cfg, Arc::new(NullObserver))
        .await
        .unwrap();

    assert_eq!(result.created, 200);
    assert_eq!(ops.peak_concurrent_applies(), CONCURRENCY);
    assert_eq!(start.elapsed(), secs(4), "200 nodes in batches of 64");
}

/// A node task panic is a fatal engine error rather than
/// a lost node.
#[tokio::test(start_paused = true)]
async fn panicking_node_is_fatal() {
    let manifests = vec![m("ConfigMap", "boom", &[]), m("ConfigMap", "ok", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("ConfigMap", "boom"),
        NodeScript::default().apply(Behaviour::Panic("scripted panic".into())),
    );
    let cfg = config(quiet_watchdog());

    let err = run(&ops, plan_of(&manifests), &cfg, Arc::new(NullObserver))
        .await
        .unwrap_err();

    let DeployError::Internal { message, .. } = err else {
        panic!("expected Internal, got {err}");
    };
    assert!(message.contains("panicked"), "{message}");
}

/// Gated applies: the run does not finish until the test opens the gate,
/// and does finish then. Pins the fake's central property.
#[tokio::test(start_paused = true)]
async fn gated_apply_completes_only_when_released() {
    let manifests = vec![m("ConfigMap", "g", &[])];
    let ops = Arc::new(ScriptedOps::new());
    let gate = Gate::new();
    ops.script(
        rid("ConfigMap", "g"),
        NodeScript::default().apply(Behaviour::Gate(gate.clone(), Ok(ApplyAction::Created))),
    );
    let cfg = config(quiet_watchdog());
    let ops2 = ops.clone();
    let handle =
        tokio::spawn(
            async move { run(&ops2, plan_of(&manifests), &cfg, Arc::new(NullObserver)).await },
        );
    tokio::time::sleep(secs(10)).await;
    assert!(!handle.is_finished());
    gate.open();
    let result = handle.await.unwrap().unwrap();
    assert_eq!(result.created, 1);
}

/// Return a plan that replaces `manifest` because `fields` changed.
fn replace_plan(manifest: &Value, fields: &[&str], owned: Owned) -> DeployPlan {
    let graph = ResourceGraph::from_manifests(std::slice::from_ref(manifest)).unwrap();
    let change = FixedChange {
        fields: fields.iter().map(|f| f.to_string()).collect(),
        owned,
        loses_data: false,
        claims_unchanged: false,
    };
    let changes = vec![ChangeAction::Replace(
        manifest.clone(),
        ReplaceReason::FixedFields(change),
    )];
    DeployPlan::from_graph_and_changes(&graph, &changes).unwrap()
}

/// The applied hash of a replaced object is recorded as soon as the new
/// object exists, before the wait for it to be ready. A run that stops
/// during the wait then leaves a record of the new object.
#[tokio::test(start_paused = true)]
async fn a_replace_records_the_applied_hash_before_it_waits_for_readiness() {
    let manifest = m("StatefulSet", "db", &[]);
    let id = rid("StatefulSet", "db");
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        id.clone(),
        NodeScript::default()
            .live(Behaviour::Now(Ok(Some(manifest.clone()))))
            .recreate(Behaviour::Now(Ok(ApplyAction::Created))),
    );
    run(
        &ops,
        replace_plan(&manifest, &["spec.selector"], Owned::Deleted),
        &config(quiet_watchdog()),
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();
    let calls = ops.calls();
    let at = |call: &Call| calls.iter().position(|c| c == call).unwrap();
    let replaced = at(&Call::ReplaceStart(id.clone(), Owned::Deleted));
    let written = at(&Call::WriteApplied);
    assert!(
        replaced < written && written < at(&Call::ReadyStart(id)),
        "{calls:?}"
    );
}

/// An object the plan replaces is deleted and created again without an
/// apply first, and the delete does what the plan says to the objects it
/// owns. The event names the fields that changed.
#[tokio::test(start_paused = true)]
async fn a_planned_replace_deletes_and_creates_the_object() {
    for owned in [Owned::Deleted, Owned::Kept] {
        let manifest = m("StatefulSet", "db", &[]);
        let id = rid("StatefulSet", "db");
        let ops = Arc::new(ScriptedOps::new());
        ops.script(
            id.clone(),
            NodeScript::default()
                .live(Behaviour::Now(Ok(Some(manifest.clone()))))
                .recreate(Behaviour::Now(Ok(ApplyAction::Created))),
        );
        let observer = Arc::new(Recorder::default());
        let result = run(
            &ops,
            replace_plan(&manifest, &["spec.serviceName"], owned),
            &config(quiet_watchdog()),
            observer.clone(),
        )
        .await
        .unwrap();
        assert_eq!((result.created, result.failed), (1, 0));
        let calls = ops.calls();
        assert!(calls.contains(&Call::ReplaceStart(id.clone(), owned)));
        assert!(!calls.contains(&Call::ApplyStart(id.clone())));
        let replaced = observer.0.lock().unwrap().iter().any(|e| {
            matches!(
                e,
                DeployEvent::NodeStateChanged {
                    kind: TransitionKind::Replace,
                    detail: Some(NodeDetail::Replaced { fields, owned: o, .. }),
                    ..
                } if fields == &["spec.serviceName".to_string()] && *o == owned
            )
        });
        assert!(replaced, "no replaced event for {owned:?}");
    }
}

/// A planned replace of an object that is not on the cluster applies it.
#[tokio::test(start_paused = true)]
async fn a_planned_replace_of_a_missing_object_applies_it() {
    let manifest = m("Deployment", "web", &[]);
    let id = rid("Deployment", "web");
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        id.clone(),
        NodeScript::default()
            .live(Behaviour::Now(Ok(None)))
            .apply(Behaviour::Now(Ok(ApplyAction::Created))),
    );
    let result = run(
        &ops,
        replace_plan(&manifest, &["spec.selector"], Owned::Deleted),
        &config(quiet_watchdog()),
        Arc::new(NullObserver),
    )
    .await
    .unwrap();
    assert_eq!(result.created, 1);
    let calls = ops.calls();
    assert!(calls.contains(&Call::ApplyStart(id)));
    assert!(!calls.iter().any(|c| matches!(c, Call::ReplaceStart(..))));
}

/// A planned replace that fails names the fields in its message.
#[tokio::test(start_paused = true)]
async fn a_failed_replace_names_the_fields() {
    let manifest = m("Deployment", "web", &[]);
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "web"),
        NodeScript::default()
            .live(Behaviour::Now(Ok(Some(manifest.clone()))))
            .recreate(Behaviour::Now(Err(ApplyFailure::Other("boom".into())))),
    );
    let observer = Arc::new(Recorder::default());
    let result = run(
        &ops,
        replace_plan(&manifest, &["spec.selector"], Owned::Deleted),
        &config(quiet_watchdog()),
        observer.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 1);
    let named = observer.0.lock().unwrap().iter().any(|e| {
        matches!(
            e,
            DeployEvent::NodeStateChanged {
                detail: Some(NodeDetail::ApplyFailed(message)),
                ..
            } if message == "replace (spec.selector changed) failed: boom"
        )
    });
    assert!(named);
}

/// An apply that Kubernetes refuses for a fixed field fails the node. The
/// engine replaces only what the plan says, even when the object is also
/// an orphan the deploy may delete.
#[tokio::test(start_paused = true)]
async fn an_immutable_refusal_is_never_answered_with_a_replace() {
    let manifests = vec![m("Deployment", "sts", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "sts"),
        NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::ImmutableConflict))),
    );
    let cfg = config(quiet_watchdog());
    let orphans = [rid("Deployment", "sts")];
    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &manifests,
        PrunePolicy::Skip,
        &cfg,
        Arc::new(NullObserver),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 1);
    assert!(
        !ops.calls()
            .iter()
            .any(|c| matches!(c, Call::ReplaceStart(..)))
    );
}

/// A planned replace of a CRD fails the node: re-creating it would delete
/// every custom resource of its kind.
#[tokio::test(start_paused = true)]
async fn a_planned_replace_of_a_crd_is_refused() {
    let manifest = m("CustomResourceDefinition", "widgets.example.com", &[]);
    let crd = rid("CustomResourceDefinition", "widgets.example.com");
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        crd.clone(),
        NodeScript::default().live(Behaviour::Now(Ok(Some(manifest.clone())))),
    );
    let result = run(
        &ops,
        replace_plan(&manifest, &["spec.group"], Owned::Deleted),
        &config(quiet_watchdog()),
        Arc::new(NullObserver),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 1);
    assert!(
        !ops.calls()
            .iter()
            .any(|c| matches!(c, Call::ReplaceStart(..) | Call::Delete(_)))
    );
}

/// The refusal names the kind and what deleting it would take with it;
/// ordinary kinds are not refused.
#[test]
fn recreate_refusal_names_the_consequence() {
    let crd = recreate_refusal(&rid("CustomResourceDefinition", "widgets.example.com"))
        .expect("a CRD is refused");
    assert!(crd.contains("every custom resource of that kind"), "{crd}");
    assert!(crd.contains("kubectl"), "{crd}");
    let ns = recreate_refusal(&ResourceId {
        group: String::new(),
        kind: "Namespace".into(),
        namespace: CLUSTER_SCOPED.into(),
        name: "apps".into(),
    })
    .expect("a Namespace is refused");
    assert!(ns.contains("deletes everything in it"), "{ns}");
    assert!(recreate_refusal(&rid("Job", "probe")).is_none());
    let custom = ResourceId {
        group: "example.com".into(),
        kind: "Namespace".into(),
        namespace: CLUSTER_SCOPED.into(),
        name: "apps".into(),
    };
    assert!(
        recreate_refusal(&custom).is_none(),
        "a custom kind named Namespace is recreated like any other"
    );
}

fn rerun_details(rec: &Recorder) -> Vec<String> {
    rec.0
        .lock()
        .unwrap()
        .iter()
        .filter_map(|e| match e {
            DeployEvent::NodeStateChanged {
                detail: Some(NodeDetail::Rerun { reason }),
                ..
            } => Some(reason.clone()),
            _ => None,
        })
        .collect()
}

/// A changed Job carrying `kix.run/rerun`
/// with a live object is deleted and created again, not applied. The
/// delete goes through `replace`, never through the prune
/// path, and the node reports `Rerun`.
#[tokio::test(start_paused = true)]
async fn rerun_job_with_live_object_is_recreated() {
    let manifests = vec![rerun_m("Job", "probe", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Job", "probe"),
        NodeScript::default().live(Behaviour::Now(Ok(Some(live_job(false))))),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_of(&manifests),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.configured, 1);
    assert_eq!(result.failed, 0);
    let calls = ops.calls();
    assert!(calls.contains(&Call::ReplaceStart(rid("Job", "probe"), Owned::Deleted)));
    assert!(!calls.iter().any(|c| matches!(c, Call::ApplyStart(_))));
    assert!(!calls.iter().any(|c| matches!(c, Call::Delete(_))));
    assert_eq!(rerun_details(&rec), vec!["changed since the last run"]);
}

/// Nothing live (first deploy, or deleted by hand): a plain apply, no
/// delete.
#[tokio::test(start_paused = true)]
async fn rerun_job_without_live_object_is_applied() {
    let manifests = vec![rerun_m("Job", "probe", &[])];
    let ops = Arc::new(ScriptedOps::new());
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_of(&manifests),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.created, 1);
    let calls = ops.calls();
    assert!(calls.contains(&Call::GetLive(rid("Job", "probe"))));
    assert!(calls.contains(&Call::ApplyStart(rid("Job", "probe"))));
    assert!(!calls.iter().any(|c| matches!(c, Call::ReplaceStart(..))));
    assert!(rerun_details(&rec).is_empty());
}

/// Return `plan` after the plan saw the last run of `probe` fail.
fn probe_failed(mut plan: DeployPlan) -> DeployPlan {
    plan.rerun_failed(&HashSet::from([rid("Job", "probe")]));
    plan
}

/// An unchanged probe whose live Job failed runs again on the next
/// deploy without a manual delete.
#[tokio::test(start_paused = true)]
async fn skipped_rerun_job_that_failed_is_recreated() {
    let manifests = vec![rerun_m("Job", "probe", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Job", "probe"),
        NodeScript::default().live(Behaviour::Now(Ok(Some(live_job(true))))),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        probe_failed(plan_with_skips(&manifests, &["probe"])),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.configured, 1);
    assert_eq!(result.unchanged, 0);
    assert!(
        ops.calls()
            .contains(&Call::ReplaceStart(rid("Job", "probe"), Owned::Deleted))
    );
    assert_eq!(rerun_details(&rec), vec!["the last run failed"]);
}

/// Build a plan that applies `manifests` in place, as the diff does for a
/// rerun Job whose own content did not change.
fn plan_in_place(manifests: &[Value]) -> DeployPlan {
    let graph = ResourceGraph::from_manifests(manifests).unwrap();
    let changes: Vec<ChangeAction> = manifests
        .iter()
        .map(|m| ChangeAction::Apply(m.clone()))
        .collect();
    DeployPlan::from_graph_and_changes(&graph, &changes).unwrap()
}

/// A rerun Job whose own content did not change, and whose last run
/// succeeded, is applied in place and does not run again.
#[tokio::test(start_paused = true)]
async fn rerun_job_with_the_same_content_is_applied_in_place() {
    let manifests = vec![rerun_m("Job", "probe", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Job", "probe"),
        NodeScript::default().live(Behaviour::Now(Ok(Some(live_job(false))))),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_in_place(&manifests),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 0);
    let calls = ops.calls();
    assert!(calls.contains(&Call::ApplyStart(rid("Job", "probe"))));
    assert!(!calls.iter().any(|c| matches!(c, Call::ReplaceStart(..))));
    assert!(rerun_details(&rec).is_empty());
}

/// A rerun Job whose own content did not change and whose last run failed
/// runs again, as an unchanged one does, and the deploy names the failed run
/// as the reason.
#[tokio::test(start_paused = true)]
async fn rerun_job_applied_in_place_that_failed_is_recreated() {
    let manifests = vec![rerun_m("Job", "probe", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Job", "probe"),
        NodeScript::default().live(Behaviour::Now(Ok(Some(live_job(true))))),
    );
    let rec = Arc::new(Recorder::default());
    run(
        &ops,
        probe_failed(plan_in_place(&manifests)),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert!(
        ops.calls()
            .contains(&Call::ReplaceStart(rid("Job", "probe"), Owned::Deleted))
    );
    assert_eq!(rerun_details(&rec), vec!["the last run failed"]);
}

/// An unchanged probe whose live Job succeeded is left alone: counted
/// unchanged and stamped with the activation like any Skip node.
#[tokio::test(start_paused = true)]
async fn skipped_rerun_job_that_succeeded_is_left_alone() {
    let manifests = vec![rerun_m("Job", "probe", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Job", "probe"),
        NodeScript::default().live(Behaviour::Now(Ok(Some(live_job(false))))),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["probe"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.unchanged, 1);
    assert_eq!(result.configured, 0);
    let calls = ops.calls();
    assert!(calls.contains(&Call::GetLive(rid("Job", "probe"))));
    assert!(calls.contains(&Call::Migrate(rid("Job", "probe"))));
    assert!(!calls.iter().any(|c| matches!(c, Call::ReplaceStart(..))));
    assert!(!calls.iter().any(|c| matches!(c, Call::ApplyStart(_))));
    assert!(rerun_details(&rec).is_empty());
}

/// An unchanged probe whose live Job failed, in a plan that did not run it
/// again (the operator's), is reported as failed and never deleted: the
/// gate stays red instead of reading as healthy, and nothing loops.
#[tokio::test(start_paused = true)]
async fn skipped_rerun_job_the_plan_left_is_reported_not_retried() {
    let manifests = vec![rerun_m("Job", "probe", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Job", "probe"),
        NodeScript::default().live(Behaviour::Now(Ok(Some(live_job(true))))),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["probe"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 1);
    assert_eq!(result.unchanged, 0);
    let calls = ops.calls();
    assert!(calls.contains(&Call::GetLive(rid("Job", "probe"))));
    assert!(!calls.iter().any(|c| matches!(c, Call::ReplaceStart(..))));
    assert!(!calls.iter().any(|c| matches!(c, Call::Delete(_))));
    assert!(rerun_details(&rec).is_empty());
    let failed: Vec<String> = rec
        .0
        .lock()
        .unwrap()
        .iter()
        .filter_map(|e| match e {
            DeployEvent::NodeStateChanged {
                verdict: Verdict::Failed { message },
                ..
            } => Some(message.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(failed.len(), 1);
    assert!(failed[0].contains("which failed"), "{}", failed[0]);
}

fn failed_messages(rec: &Recorder) -> Vec<String> {
    rec.0
        .lock()
        .unwrap()
        .iter()
        .filter_map(|e| match e {
            DeployEvent::NodeStateChanged {
                verdict: Verdict::Failed { message },
                ..
            } => Some(message.clone()),
            _ => None,
        })
        .collect()
}

/// An unchanged Job without `kix.run/rerun` whose live object failed is
/// reported as failed and never deleted or recreated: a bootstrap Job that
/// exhausted its backoff must not read as healthy on the next deploy or
/// reconcile.
#[tokio::test(start_paused = true)]
async fn skipped_plain_job_that_failed_is_reported_never_deleted() {
    let manifests = vec![m("Job", "bootstrap", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Job", "bootstrap"),
        NodeScript::default().live(Behaviour::Now(Ok(Some(live_job_named("bootstrap", true))))),
    );
    let mut plan = plan_with_skips(&manifests, &["bootstrap"]);
    plan.rerun_failed(&HashSet::from([rid("Job", "bootstrap")]));
    let rec = Arc::new(Recorder::default());
    let result = run(&ops, plan, &config(quiet_watchdog()), rec.clone())
        .await
        .unwrap();
    assert_eq!(result.failed, 1);
    assert_eq!(result.unchanged, 0);
    let calls = ops.calls();
    assert!(calls.contains(&Call::GetLive(rid("Job", "bootstrap"))));
    assert!(!calls.iter().any(|c| matches!(c, Call::ReplaceStart(..))));
    assert!(!calls.iter().any(|c| matches!(c, Call::Delete(_))));
    assert!(!calls.iter().any(|c| matches!(c, Call::ApplyStart(_))));
    let failed = failed_messages(&rec);
    assert_eq!(failed.len(), 1);
    assert!(
        failed[0].contains("which failed. Change an input, or delete the Job with kubectl"),
        "{}",
        failed[0]
    );
}

/// An unchanged Job without `kix.run/rerun` whose live object succeeded, or
/// is gone, counts as unchanged. A skipped non-Job is never read.
#[tokio::test(start_paused = true)]
async fn skipped_plain_job_that_succeeded_is_unchanged() {
    let manifests = vec![
        m("Job", "bootstrap", &[]),
        m("Job", "gone", &[]),
        m("ConfigMap", "cm", &[]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Job", "bootstrap"),
        NodeScript::default().live(Behaviour::Now(Ok(Some(live_job_named("bootstrap", false))))),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["bootstrap", "gone", "cm"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 0);
    assert_eq!(result.unchanged, 3);
    let calls = ops.calls();
    assert!(calls.contains(&Call::GetLive(rid("Job", "bootstrap"))));
    assert!(calls.contains(&Call::GetLive(rid("Job", "gone"))));
    assert!(!calls.contains(&Call::GetLive(rid("ConfigMap", "cm"))));
    assert!(!calls.iter().any(|c| matches!(c, Call::ReplaceStart(..))));
}

/// The plan reads the last run of every unchanged Job and of every Job under
/// `kix.run/rerun`. A rerun Job whose run failed runs again, whether or not
/// its content changed, and the plan returns the other failed unchanged
/// Jobs for the run to report.
#[tokio::test]
async fn read_last_runs_reruns_failed_rerun_jobs_and_names_the_others() {
    let api = crate::cluster::fake_api::FakeApi::new([
        live_job_named("bootstrap", true),
        live_job_named("probe", true),
        live_job_named("done", false),
        live_job_named("applied", true),
    ]);
    let client = api.client();
    let discovery = crate::cluster::discovery::discover_resources(&client)
        .await
        .unwrap();
    let manifests = vec![
        m("Job", "bootstrap", &[]),
        rerun_m("Job", "probe", &[]),
        m("Job", "done", &[]),
        rerun_m("Job", "applied", &[]),
        m("ConfigMap", "cm", &[]),
    ];
    let mut plan = plan_with_skips(&manifests, &["bootstrap", "probe", "done", "cm"]);
    let failed = plan.read_last_runs(&client, &discovery).await;
    assert_eq!(
        failed,
        LastRuns::Read {
            failed: vec![rid("Job", "bootstrap")]
        }
    );
    let reruns: Vec<(&NodeId, &'static str)> = plan
        .nodes()
        .iter()
        .filter_map(|n| match &n.action {
            ChangeAction::Replace(_, reason) => Some((&n.id, reason.rerun()?.as_str())),
            _ => None,
        })
        .collect();
    assert_eq!(
        reruns,
        vec![
            (
                &NodeId::Resource(rid("Job", "probe")),
                "the last run failed"
            ),
            (
                &NodeId::Resource(rid("Job", "applied")),
                "the last run failed"
            ),
        ]
    );
}

/// A Job whose kind Kix may neither list nor get leaves the answer unknown,
/// so the plan does not say that nothing failed. A Job of a group the
/// cluster does not serve is not on the cluster, so it never counts as
/// failed.
#[tokio::test]
async fn read_last_runs_does_not_answer_for_a_job_it_cannot_read() {
    let api = crate::cluster::fake_api::FakeApi::new([live_job_named("done", false)]);
    api.fail_next("/apis/batch/v1/jobs", 1, 403);
    api.fail_next("/apis/batch/v1/namespaces/default/jobs/done", 1, 403);
    let client = api.client();
    let discovery = crate::cluster::discovery::discover_resources(&client)
        .await
        .unwrap();
    let manifests = vec![m("Job", "done", &[])];
    let mut plan = plan_with_skips(&manifests, &["done"]);
    assert_eq!(
        plan.read_last_runs(&client, &discovery).await,
        LastRuns::Unreadable
    );
    assert_eq!(
        plan.read_last_runs(&client, &discovery).await,
        LastRuns::Read { failed: vec![] }
    );

    let api = crate::cluster::fake_api::FakeApi::new([live_job_named("other", true)]);
    let client = api.client();
    let mut other = rerun_m("Job", "other", &[]);
    other["apiVersion"] = json!("batch.volcano.sh/v1alpha1");
    let mut plan = plan_with_skips(&[other], &["other"]);
    assert_eq!(
        plan.read_last_runs(&client, &discovery).await,
        LastRuns::Read { failed: vec![] },
        "a Job outside `batch` has no last run to read"
    );
}

/// The `batch` Job is read through its own group's API, even where `/apis`
/// lists another group with a `Job` kind first. A kind named `Job` in another
/// group is not a Job: it is not read for a last run and does not run again
/// under `kix.run/rerun`.
#[tokio::test]
async fn read_last_runs_reads_each_job_through_its_own_group() {
    use crate::cluster::fake_api::OTHER_JOB_GROUP;
    let mut other_failed = live_job_named("x", true);
    other_failed["apiVersion"] = json!(format!("{OTHER_JOB_GROUP}/v1alpha1"));
    let api = crate::cluster::fake_api::FakeApi::new([live_job_named("x", false), other_failed]);
    let client = api.client();
    let discovery = crate::cluster::discovery::discover_resources(&client)
        .await
        .unwrap();

    let mut plan = plan_with_skips(&[m("Job", "x", &[])], &["x"]);
    assert_eq!(
        plan.read_last_runs(&client, &discovery).await,
        LastRuns::Read { failed: vec![] }
    );

    let mut other = m("Job", "x", &[]);
    other["apiVersion"] = json!(format!("{OTHER_JOB_GROUP}/v1alpha1"));
    let mut plan = plan_with_skips(&[other.clone()], &["x"]);
    assert_eq!(
        plan.read_last_runs(&client, &discovery).await,
        LastRuns::Read { failed: vec![] }
    );
    assert!(
        !api.requests()
            .iter()
            .any(|r| r.contains(OTHER_JOB_GROUP) && r.contains("/jobs/")),
        "{:?}",
        api.requests()
    );

    other["metadata"]["annotations"][keys::RERUN] = json!("on-change");
    let mut plan = plan_with_skips(&[other], &["x"]);
    assert_eq!(
        plan.read_last_runs(&client, &discovery).await,
        LastRuns::Read { failed: vec![] }
    );
    assert!(
        !plan
            .nodes()
            .iter()
            .any(|n| matches!(n.action, ChangeAction::Replace(..))),
        "the other group's Job does not run again"
    );
    assert!(
        !api.requests()
            .iter()
            .any(|r| r.contains(OTHER_JOB_GROUP) && r.contains("/jobs/")),
        "{:?}",
        api.requests()
    );
}

/// Under dry run a changed rerun Job with a live object still takes the
/// recreate path (the ops layer answers without writing) and reports
/// `Rerun`, so a preview shows what the real deploy will do.
#[tokio::test(start_paused = true)]
async fn rerun_job_under_dry_run_reports_rerun() {
    let manifests = vec![rerun_m("Job", "probe", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.set_dry_run(true);
    ops.script(
        rid("Job", "probe"),
        NodeScript::default()
            .live(Behaviour::Now(Ok(Some(live_job(false)))))
            .recreate(Behaviour::Now(Ok(ApplyAction::Created))),
    );
    let cfg = config(quiet_watchdog());
    let rec = Arc::new(Recorder::default());
    let result = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap();
    assert_eq!(result.failed, 0);
    assert_eq!(result.created, 1);
    assert!(
        ops.calls()
            .contains(&Call::ReplaceStart(rid("Job", "probe"), Owned::Deleted))
    );
    assert_eq!(rerun_details(&rec), vec!["changed since the last run"]);
}

/// A delete that never completes (stuck finalizer) fails the node with
/// the ops layer's message instead of a blind re-apply.
#[tokio::test(start_paused = true)]
async fn rerun_job_still_present_after_delete_fails_the_node() {
    let manifests = vec![rerun_m("Job", "probe", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Job", "probe"),
        NodeScript::default()
            .live(Behaviour::Now(Ok(Some(live_job(false)))))
            .recreate(Behaviour::Now(Err(ApplyFailure::Other(
                "Job/default/probe still exists 30s after delete (stuck finalizer?); not re-applied".into(),
            )))),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_of(&manifests),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 1);
    let failed: Vec<String> = rec
        .0
        .lock()
        .unwrap()
        .iter()
        .filter_map(|e| match e {
            DeployEvent::NodeStateChanged {
                verdict: Verdict::Failed { message },
                ..
            } => Some(message.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(failed.len(), 1);
    assert!(
        failed[0].contains("still exists 30s after delete"),
        "{}",
        failed[0]
    );
    assert!(
        failed[0].contains("changed since the last run"),
        "{}",
        failed[0]
    );
}

/// A hung discovery refresh is bounded and named in the error.
#[tokio::test(start_paused = true)]
async fn hung_rediscovery_is_reported_and_aborted() {
    let manifests = vec![
        m("CustomResourceDefinition", "widgets", &[]),
        m("Widget", "w", &["widgets"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.default_rediscover(Behaviour::Hang);
    let rec = Arc::new(Recorder::default());
    let cfg = config(StallPolicy {
        warn_after: secs(10),
        abort_after: Some(secs(30)),
    });

    let start = Instant::now();
    let err = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap_err();

    let DeployError::Cancelled { reason, partial } = err else {
        panic!("expected Cancelled, got {err}");
    };
    assert!(reason.contains("⟦api-discovery⟧ (discovery, 3"), "{reason}");
    assert!(start.elapsed() >= secs(30) && start.elapsed() < secs(36));
    assert_eq!(partial.created, 1);
    assert_eq!(
        partial.cancelled, 1,
        "the dependent never ran and is Cancelled"
    );
    assert!(
        ops.time_of(|c| *c == Call::ApplyStart(rid("Widget", "w")))
            .is_none()
    );
    assert_eq!(rec.terminal_count(&NodeId::Resource(rid("Widget", "w"))), 1);
}

/// The migration write to an unchanged resource is bounded by the watchdog.
#[tokio::test(start_paused = true)]
async fn hung_migration_write_of_unchanged_resource_is_bounded() {
    let manifests = vec![m("ConfigMap", "same", &[]), m("ConfigMap", "new", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.migrate_behaviour(Behaviour::Hang);
    let rec = Arc::new(Recorder::default());
    let cfg = config(quiet_watchdog());

    let start = Instant::now();
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["same"]),
        &cfg,
        rec.clone(),
    )
    .await
    .unwrap();

    assert_eq!(result.unchanged, 1);
    assert_eq!(result.created, 1);
    assert!(
        ops.calls()
            .contains(&Call::Migrate(rid("ConfigMap", "same")))
    );
    assert_eq!(start.elapsed(), INLINE_BEST_EFFORT_TIMEOUT);
    let failures = rec.best_effort_failures();
    assert_eq!(failures.len(), 1, "{failures:?}");
    assert!(
        failures[0].starts_with("metadata of unchanged resources: 1 of 1"),
        "{failures:?}"
    );
}

/// A hung prune delete is reported as failed. Namespaces are never pruned.
#[tokio::test(start_paused = true)]
async fn hung_prune_delete_is_bounded() {
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.delete_behaviour(Behaviour::Hang);
    let rec = Arc::new(Recorder::default());
    let cfg = config(quiet_watchdog());
    let prune = PrunePolicy::Delete;
    let orphans = [rid("ConfigMap", "old"), rid("Namespace", "ns")];
    let old = [m("ConfigMap", "old", &[]), m("Namespace", "ns", &[])];

    let start = Instant::now();
    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        prune,
        &cfg,
        rec.clone(),
    )
    .await
    .unwrap();

    assert_eq!(result.pruned, 0);
    assert_eq!(
        result.failed, 1,
        "the hung delete counts as failed: {result:?}"
    );
    assert_eq!(start.elapsed(), INLINE_BEST_EFFORT_TIMEOUT);
    let delete_calls: Vec<Call> = ops
        .calls()
        .into_iter()
        .filter(|c| matches!(c, Call::Delete(_)))
        .collect();
    assert_eq!(delete_calls, vec![Call::Delete(rid("ConfigMap", "old"))]);
    // The announced prune list matches what is acted on: the Namespace
    // is never deleted, so it is announced as kept.
    assert_eq!(
        rec.prune_starts(),
        vec![(
            1,
            vec![rid("ConfigMap", "old")],
            vec![rid("Namespace", "ns")],
            true
        )]
    );
    let failed: Vec<(NodeId, Verdict)> = rec
        .terminals()
        .into_iter()
        .filter(|(_, v)| matches!(v, Verdict::Failed { .. }))
        .collect();
    assert_eq!(failed.len(), 1);
    assert_eq!(failed[0].0, NodeId::Resource(rid("ConfigMap", "old")));
}

/// Under warn-only, a Namespace orphan is announced as kept, apart from
/// the orphans the policy reports, and nothing is deleted.
#[tokio::test(start_paused = true)]
async fn warn_only_announces_a_namespace_orphan_as_kept() {
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    let rec = Arc::new(Recorder::default());
    let cfg = config(quiet_watchdog());
    let prune = PrunePolicy::WarnOnly;
    let orphans = [rid("ConfigMap", "old"), rid("Namespace", "ns")];
    let old = [m("ConfigMap", "old", &[]), m("Namespace", "ns", &[])];

    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        prune,
        &cfg,
        rec.clone(),
    )
    .await
    .unwrap();

    assert_eq!(result.pruned, 0);
    assert!(!ops.calls().iter().any(|c| matches!(c, Call::Delete(_))));
    assert_eq!(
        rec.prune_starts(),
        vec![(
            1,
            vec![rid("ConfigMap", "old")],
            vec![rid("Namespace", "ns")],
            false
        )]
    );
}

/// Under `--prune`, an orphan whose package set `whenRemoved = "keep"` on it
/// is announced as kept with the never-pruned kinds and is not deleted.
#[tokio::test(start_paused = true)]
async fn delete_keeps_an_orphan_its_package_keeps_when_removed() {
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    let rec = Arc::new(Recorder::default());
    let cfg = config(quiet_watchdog());
    let orphans = [rid("ConfigMap", "old"), rid("ConfigMap", "settings")];
    let mut settings = m("ConfigMap", "settings", &[]);
    settings["metadata"]["annotations"][keys::WHEN_REMOVED] = json!(keys::WHEN_REMOVED_KEEP);
    let old = [m("ConfigMap", "old", &[]), settings];

    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        PrunePolicy::Delete,
        &cfg,
        rec.clone(),
    )
    .await
    .unwrap();

    assert_eq!(result.pruned, 1);
    let deleted: Vec<ResourceId> = ops
        .calls()
        .into_iter()
        .filter_map(|c| match c {
            Call::Delete(r) => Some(r),
            _ => None,
        })
        .collect();
    assert_eq!(deleted, vec![rid("ConfigMap", "old")]);
    assert_eq!(
        rec.prune_starts(),
        vec![(
            1,
            vec![rid("ConfigMap", "old")],
            vec![rid("ConfigMap", "settings")],
            true
        )]
    );
}

/// Finalize is told whether a prunable orphan is still on the cluster:
/// true when the policy keeps one or a delete fails, false when every
/// delete succeeds or the only orphans are kinds prune never deletes.
#[tokio::test(start_paused = true)]
async fn finalize_learns_whether_orphans_were_left() {
    async fn orphans_left(
        policy: PrunePolicy,
        orphans: &[ResourceId],
        delete: Behaviour<Result<Pruned, String>>,
    ) -> bool {
        let manifests = vec![m("ConfigMap", "keep", &[])];
        let old = [m("ConfigMap", "old", &[]), m("Namespace", "ns", &[])];
        let ops = Arc::new(ScriptedOps::new());
        ops.delete_behaviour(delete);
        let cfg = config(quiet_watchdog());
        let prune = policy;
        let _ = run_with_orphans(
            &ops,
            plan_of(&manifests),
            orphans,
            &old,
            prune,
            &cfg,
            Arc::new(Recorder::default()),
        )
        .await;
        let finalized: Vec<bool> = ops
            .calls()
            .into_iter()
            .filter_map(|c| match c {
                Call::Finalize { orphans_left, .. } => Some(orphans_left),
                _ => None,
            })
            .collect();
        assert_eq!(finalized.len(), 1, "finalize runs once");
        finalized[0]
    }
    let cm = [rid("ConfigMap", "old")];
    let ns = [rid("Namespace", "ns")];
    let ok = || {
        Behaviour::Now(Ok(Pruned::Deleted {
            uid: None,
            finalizers: Vec::new(),
        }))
    };

    assert!(orphans_left(PrunePolicy::WarnOnly, &cm, ok()).await);
    assert!(orphans_left(PrunePolicy::Skip, &cm, ok()).await);
    assert!(!orphans_left(PrunePolicy::Delete, &cm, ok()).await);
    assert!(
        orphans_left(
            PrunePolicy::Delete,
            &cm,
            Behaviour::Now(Err("denied".into()))
        )
        .await
    );
    assert!(!orphans_left(PrunePolicy::WarnOnly, &ns, ok()).await);
    // A delete the guard refused because the object changed leaves it
    // for the next prune; one another Kix cluster still deploys does not.
    let changed = Pruned::Changed(rid("ConfigMap", "old"));
    assert!(orphans_left(PrunePolicy::Delete, &cm, Behaviour::Now(Ok(changed))).await);
    let shared = Pruned::Kept(crate::cluster::inventory::SharedOrphan {
        rid: rid("ConfigMap", "old"),
        clusters: vec!["b".into()],
    });
    assert!(!orphans_left(PrunePolicy::Delete, &cm, Behaviour::Now(Ok(shared))).await);
    // An orphan of a kind the cluster does not serve cannot exist, so it
    // is not left for the next prune.
    assert!(
        !orphans_left(
            PrunePolicy::Delete,
            &cm,
            Behaviour::Now(Ok(Pruned::NotServed))
        )
        .await
    );
}

/// A prune that found nothing to delete says why on its ready event and is
/// not counted as pruned, while one that deleted the object carries no such
/// detail and is.
#[tokio::test(start_paused = true)]
async fn a_prune_with_nothing_to_delete_says_so() {
    for (answer, said) in [
        (Pruned::NotServed, Pruned::NotServed.already_gone()),
        (
            Pruned::Deleted {
                uid: None,
                finalizers: Vec::new(),
            },
            None,
        ),
    ] {
        let ops = Arc::new(ScriptedOps::new());
        ops.delete_behaviour(Behaviour::Now(Ok(answer)));
        let recorder = Arc::new(Recorder::default());
        let orphan = rid("ConfigMap", "old");
        let result = run_with_orphans(
            &ops,
            plan_of(&[m("ConfigMap", "keep", &[])]),
            std::slice::from_ref(&orphan),
            &[],
            PrunePolicy::Delete,
            &config(quiet_watchdog()),
            recorder.clone(),
        )
        .await
        .unwrap();
        let deleted = usize::from(said.is_none());
        assert_eq!((result.pruned, result.already_gone), (deleted, 1 - deleted));
        let events = recorder.0.lock().unwrap().clone();
        let ready = events.iter().find_map(|e| match e {
            DeployEvent::NodeStateChanged {
                node: NodeId::Resource(r),
                kind: TransitionKind::Delete,
                verdict: Verdict::Ready,
                detail,
            } if *r == orphan => Some(match detail {
                Some(NodeDetail::AlreadyGone(why)) => Some(why.clone()),
                _ => None,
            }),
            _ => None,
        });
        assert_eq!(ready, Some(said.map(str::to_string)));
    }
}

/// An orphan with no manifest among the old manifests is still pruned,
/// after the ones the graph orders.
#[tokio::test(start_paused = true)]
async fn an_orphan_the_old_manifests_lack_is_still_pruned() {
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    let cfg = config(quiet_watchdog());
    let prune = PrunePolicy::Delete;
    let orphans = [rid("ConfigMap", "listed"), rid("ConfigMap", "unlisted")];
    let old = [m("ConfigMap", "listed", &[])];

    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        prune,
        &cfg,
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();

    assert_eq!(result.pruned, 2);
    let deleted: Vec<ResourceId> = ops
        .calls()
        .into_iter()
        .filter_map(|c| match c {
            Call::Delete(rid) => Some(rid),
            _ => None,
        })
        .collect();
    assert_eq!(deleted, orphans.to_vec());
}

/// Run a prune of claim `data`, bound to a Retain volume, and of ConfigMap
/// `settings`, and return the objects `PruneStart` says delete data.
async fn prune_start_deletes_data(plan: DeployPlan) -> Vec<ResourceId> {
    let ops = Arc::new(ScriptedOps::new());
    let claim = rid("PersistentVolumeClaim", "data");
    let volume = ResourceId::new(
        "",
        "PersistentVolume",
        crate::manifest::types::CLUSTER_SCOPED,
        "pv-data",
    );
    ops.script(
        claim.clone(),
        NodeScript::default().live(Behaviour::Now(Ok(Some(json!({
            "apiVersion": "v1",
            "kind": "PersistentVolumeClaim",
            "metadata": { "name": "data", "namespace": "default" },
            "spec": { "volumeName": "pv-data" },
        }))))),
    );
    ops.script(
        volume,
        NodeScript::default().live(Behaviour::Now(Ok(Some(json!({
            "apiVersion": "v1",
            "kind": "PersistentVolume",
            "metadata": { "name": "pv-data" },
            "spec": { "persistentVolumeReclaimPolicy": "Retain" },
        }))))),
    );
    let recorder = Arc::new(Recorder::default());
    let old = [
        m("PersistentVolumeClaim", "data", &[]),
        m("ConfigMap", "settings", &[]),
    ];
    run_with_orphans(
        &ops,
        plan,
        &[claim, rid("ConfigMap", "settings")],
        &old,
        PrunePolicy::Delete,
        &config(quiet_watchdog()),
        recorder.clone(),
    )
    .await
    .unwrap();
    recorder
        .0
        .lock()
        .unwrap()
        .iter()
        .find_map(|e| match e {
            DeployEvent::PruneStart { deletes_data, .. } => Some(deletes_data.clone()),
            _ => None,
        })
        .expect("the prune started")
}

/// A claim bound to a volume that the reclaim policy Retain keeps does not
/// delete data. A run with no judgement from a plan reads the volume, as the
/// plan does, and reaches the same answer.
#[tokio::test(start_paused = true)]
async fn a_claim_on_a_retained_volume_does_not_delete_data_at_prune_start() {
    assert_eq!(prune_start_deletes_data(plan_of(&[])).await, Vec::new());
}

/// The run reports the plan's judgement when the plan made one.
#[tokio::test(start_paused = true)]
async fn prune_start_reports_the_plans_judgement() {
    let mut plan = plan_of(&[]);
    plan.prune_deletes_data = Some(HashSet::from([rid("ConfigMap", "settings")]));
    assert_eq!(
        prune_start_deletes_data(plan).await,
        vec![rid("ConfigMap", "settings")]
    );
}

/// An orphan the prune guard keeps is reported as kept, not as pruned or
/// failed.
#[tokio::test(start_paused = true)]
async fn a_kept_prune_delete_is_reported_as_kept() {
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    let shared = Pruned::Kept(crate::cluster::inventory::SharedOrphan {
        rid: rid("ConfigMap", "old"),
        clusters: vec!["b".into()],
    });
    ops.delete_behaviour(Behaviour::Now(Ok(shared)));
    let rec = Arc::new(Recorder::default());
    let cfg = config(quiet_watchdog());
    let prune = PrunePolicy::Delete;
    let orphans = [rid("ConfigMap", "old")];
    let old = [m("ConfigMap", "old", &[])];

    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        prune,
        &cfg,
        rec.clone(),
    )
    .await
    .unwrap();

    assert_eq!((result.pruned, result.failed), (0, 0));
    let kept: Vec<(ResourceId, String)> = rec
        .0
        .lock()
        .unwrap()
        .iter()
        .filter_map(|e| match e {
            DeployEvent::PruneKept { resource, reason } => Some((resource.clone(), reason.clone())),
            _ => None,
        })
        .collect();
    assert_eq!(kept.len(), 1);
    assert_eq!(kept[0].0, rid("ConfigMap", "old"));
    assert!(
        kept[0].1.contains("still deployed by Kix cluster b"),
        "{kept:?}"
    );
}

/// A prune delete whose object is still there after the wait fails the
/// run and names the finalizer. The orphan it depends on is kept and
/// reported, an orphan it does not depend on is still deleted, and the run
/// records that orphans are left for the next prune.
#[tokio::test(start_paused = true)]
async fn a_stuck_prune_delete_fails_and_holds_back_what_it_needs() {
    use crate::cluster::readiness::{Deletion, Stuck};
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.gone_behaviour(
        rid("ConfigMap", "cr"),
        Some("being deleted, waiting for example.com/hold"),
        Behaviour::Now(Ok(Deletion::Stuck(Stuck {
            elapsed: secs(10),
            finalizers: vec!["example.com/hold".into()],
            controllers: Vec::new(),
        }))),
    );
    let rec = Arc::new(Recorder::default());
    let cfg = config(quiet_watchdog());
    let orphans = [
        rid("ConfigMap", "cr"),
        rid("Secret", "needed"),
        rid("Secret", "other"),
    ];
    let old = [
        m("ConfigMap", "cr", &["needed"]),
        m("Secret", "needed", &[]),
        m("Secret", "other", &[]),
    ];

    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        PrunePolicy::Delete,
        &cfg,
        rec.clone(),
    )
    .await
    .unwrap();

    assert_eq!((result.pruned, result.failed), (1, 1));
    let failure = &result.failures[0];
    assert_eq!(failure.node, NodeId::Resource(rid("ConfigMap", "cr")));
    assert!(
        failure.message.starts_with("[K2794] "),
        "{}",
        failure.message
    );
    assert!(
        failure.message.contains("example.com/hold"),
        "{}",
        failure.message
    );

    let deleted: Vec<ResourceId> = ops
        .calls()
        .into_iter()
        .filter_map(|c| match c {
            Call::Delete(rid) => Some(rid),
            _ => None,
        })
        .collect();
    assert!(!deleted.contains(&rid("Secret", "needed")), "{deleted:?}");
    assert!(deleted.contains(&rid("Secret", "other")), "{deleted:?}");
    assert!(ops.calls().contains(&Call::Finalize {
        had_failures: true,
        orphans_left: true,
    }));

    let events = rec.0.lock().unwrap();
    let kept: Vec<&String> = events
        .iter()
        .filter_map(|e| match e {
            DeployEvent::PruneKept { resource, reason } if *resource == rid("Secret", "needed") => {
                Some(reason)
            }
            _ => None,
        })
        .collect();
    assert_eq!(kept.len(), 1, "{events:?}");
    assert!(kept[0].contains("ConfigMap/cr@"), "{kept:?}");
    assert!(
        events.iter().any(|e| matches!(
            e,
            DeployEvent::NodeStateChanged {
                kind: TransitionKind::Delete,
                verdict: Verdict::Running,
                detail: Some(NodeDetail::ReadinessProgress(status)),
                ..
            } if status == "being deleted, waiting for example.com/hold"
        )),
        "{events:?}"
    );
}

/// A cancel while the prune waits for a finalizer stops the run: the orphan
/// being waited for and the one behind it count as cancelled, the record is
/// marked Failed and not finalized, and the run returns the cancel. The
/// operator passes its shutdown token as the same cancel token.
#[tokio::test(start_paused = true)]
async fn a_cancel_during_the_prune_wait_stops_the_run() {
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.gone_behaviour(
        rid("ConfigMap", "cr"),
        Some("being deleted, waiting for example.com/hold"),
        Behaviour::Hang,
    );
    let cfg = config(quiet_watchdog());
    let cancel = cfg.cancel.clone();
    tokio::spawn(async move {
        tokio::time::sleep(secs(5)).await;
        cancel.cancel();
    });
    let orphans = [rid("ConfigMap", "cr"), rid("Secret", "needed")];
    let old = [
        m("ConfigMap", "cr", &["needed"]),
        m("Secret", "needed", &[]),
    ];

    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        PrunePolicy::Delete,
        &cfg,
        Arc::new(Recorder::default()),
    )
    .await;

    let Err(DeployError::Cancelled { partial, .. }) = result else {
        panic!("expected a cancelled run, got {result:?}");
    };
    assert_eq!((partial.pruned, partial.cancelled), (0, 2));
    let calls = ops.calls();
    assert!(
        calls.iter().any(|c| matches!(c, Call::Abort { .. })),
        "{calls:?}"
    );
    assert!(
        !calls.iter().any(|c| matches!(c, Call::Finalize { .. })),
        "{calls:?}"
    );
    assert!(
        !calls.contains(&Call::Delete(rid("Secret", "needed"))),
        "{calls:?}"
    );
}

/// Deletes that never finish wait at the same time, so three stuck orphans
/// cost one wait, not three, and an orphan independent of them is still
/// deleted in the same run.
#[tokio::test(start_paused = true)]
async fn stuck_prune_deletes_wait_together() {
    use crate::cluster::readiness::{Deletion, Stuck};
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    for name in ["a", "b", "c"] {
        ops.gone_behaviour(
            rid("ConfigMap", name),
            None,
            Behaviour::After(
                secs(180),
                Ok(Deletion::Stuck(Stuck {
                    elapsed: secs(180),
                    finalizers: vec!["example.com/hold".into()],
                    controllers: Vec::new(),
                })),
            ),
        );
    }
    let cfg = config(quiet_watchdog());
    let orphans = [
        rid("ConfigMap", "a"),
        rid("ConfigMap", "b"),
        rid("ConfigMap", "c"),
        rid("Secret", "free"),
    ];
    let old = [
        m("ConfigMap", "a", &[]),
        m("ConfigMap", "b", &[]),
        m("ConfigMap", "c", &[]),
        m("Secret", "free", &[]),
    ];

    let start = Instant::now();
    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        PrunePolicy::Delete,
        &cfg,
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();

    assert_eq!((result.pruned, result.failed), (1, 3));
    let waited = start.elapsed();
    assert!(waited < secs(200), "waited {waited:?}");
}

/// A stuck orphan whose kind names a controller is deleted in the
/// foreground, says whether the controller runs, and the controller is kept.
/// A stuck orphan that depends on the same workload through `requires:` is
/// deleted in the background and names no controller.
#[tokio::test(start_paused = true)]
async fn a_stuck_prune_names_the_controller() {
    use crate::cluster::readiness::{Deletion, Stuck};
    let with_deps = |name: &str, deps: &str| {
        let mut v = m("ConfigMap", name, &[]);
        v["metadata"]["annotations"][keys::DEPENDS_ON] = json!(deps);
        v
    };
    let mut operator = m("Deployment", "operator", &[]);
    operator["apiVersion"] = json!("apps/v1");
    let operator_rid = ResourceId::from_value(&operator);
    let old = [
        with_deps("cr", "controller:h_operator"),
        with_deps("plain", "requires:h_operator"),
        operator,
    ];
    let ops = Arc::new(ScriptedOps::new());
    for name in ["cr", "plain"] {
        ops.gone_behaviour(
            rid("ConfigMap", name),
            None,
            Behaviour::Now(Ok(Deletion::Stuck(Stuck {
                elapsed: secs(180),
                finalizers: vec!["example.com/hold".into()],
                controllers: Vec::new(),
            }))),
        );
    }
    ops.script(
        operator_rid.clone(),
        NodeScript::default().live(Behaviour::Now(Ok(Some(json!({
            "apiVersion": "apps/v1",
            "kind": "Deployment",
            "metadata": { "name": "operator", "namespace": "default", "generation": 1 },
            "spec": { "replicas": 1 },
            "status": { "observedGeneration": 1, "replicas": 1, "readyReplicas": 0 },
        }))))),
    );
    let orphans = [
        rid("ConfigMap", "cr"),
        rid("ConfigMap", "plain"),
        operator_rid.clone(),
    ];
    let result = run_with_orphans(
        &ops,
        plan_of(&[m("ConfigMap", "keep", &[])]),
        &orphans,
        &old,
        PrunePolicy::Delete,
        &config(quiet_watchdog()),
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();

    assert_eq!((result.pruned, result.failed), (0, 2));
    // Only the object whose kind names a controller waits for what the
    // controller made for it.
    let mut propagations = ops.propagations();
    propagations.sort_by(|a, b| a.0.name.cmp(&b.0.name));
    assert!(
        matches!(
            propagations.as_slice(),
            [(cr, kube::api::PropagationPolicy::Foreground), (plain, kube::api::PropagationPolicy::Background)]
                if cr.name == "cr" && plain.name == "plain"
        ),
        "{propagations:?}"
    );
    let message_of = |name: &str| {
        result
            .failures
            .iter()
            .find(|f| f.node == NodeId::Resource(rid("ConfigMap", name)))
            .map(|f| f.message.clone())
            .unwrap()
    };
    let cr = message_of("cr");
    assert!(
        cr.contains("ConfigMap controller Deployment.apps/operator@default is not ready ("),
        "{cr}"
    );
    assert!(
        !message_of("plain").contains("ConfigMap controller"),
        "{}",
        message_of("plain")
    );
    assert!(!ops.calls().contains(&Call::Delete(operator_rid)));
}

/// An orphan written between the read and the delete on every attempt
/// fails the prune, and an orphan it depends on is counted as left on the
/// cluster.
#[tokio::test(start_paused = true)]
async fn an_orphan_that_keeps_changing_fails_and_holds_back_what_it_needs() {
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.delete_behaviour(Behaviour::Now(Ok(Pruned::Changed(rid(
        "ConfigMap",
        "dependent",
    )))));
    let orphans = [rid("ConfigMap", "dependent"), rid("ConfigMap", "needed")];
    let old = [
        m("ConfigMap", "dependent", &["needed"]),
        m("ConfigMap", "needed", &[]),
    ];

    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        PrunePolicy::Delete,
        &config(quiet_watchdog()),
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();

    assert_eq!(
        (result.pruned, result.failed, result.kept),
        (0, 1, 1),
        "{result:?}"
    );
    assert_eq!(
        result.failures[0].node,
        NodeId::Resource(rid("ConfigMap", "dependent"))
    );
}

/// Orphans whose recorded dependencies form a cycle are kept and reported,
/// since no order deletes each after everything that needs it.
#[tokio::test(start_paused = true)]
async fn orphans_in_a_dependency_cycle_are_kept_and_reported() {
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    let rec = Arc::new(Recorder::default());
    let cfg = config(quiet_watchdog());
    let orphans = [rid("ConfigMap", "a"), rid("ConfigMap", "b")];
    let old = [m("ConfigMap", "a", &["b"]), m("ConfigMap", "b", &["a"])];

    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        PrunePolicy::Delete,
        &cfg,
        rec.clone(),
    )
    .await
    .unwrap();

    assert_eq!((result.pruned, result.kept), (0, 2));
    assert!(!ops.calls().iter().any(|c| matches!(c, Call::Delete(_))));
    let reasons: Vec<String> = rec
        .0
        .lock()
        .unwrap()
        .iter()
        .filter_map(|e| match e {
            DeployEvent::PruneKept { reason, .. } => Some(reason.clone()),
            _ => None,
        })
        .collect();
    assert_eq!(reasons.len(), 2, "{reasons:?}");
    assert!(reasons[0].contains("cycle"), "{reasons:?}");
    assert!(ops.calls().contains(&Call::Finalize {
        had_failures: false,
        orphans_left: true,
    }));
}

/// An operator-run prune tells its reader what the operator does next, not
/// to run a command or pass a flag, and explains a stuck delete once.
#[tokio::test(start_paused = true)]
async fn an_operator_prune_says_what_the_operator_does() {
    use crate::cluster::readiness::{Deletion, Stuck};
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    for name in ["a", "b"] {
        ops.gone_behaviour(
            rid("ConfigMap", name),
            None,
            Behaviour::Now(Ok(Deletion::Stuck(Stuck {
                elapsed: secs(300),
                finalizers: vec!["example.com/cleanup".into()],
                controllers: Vec::new(),
            }))),
        );
    }
    let mut cfg = config(quiet_watchdog());
    cfg.names_flags = false;
    let orphans = [rid("ConfigMap", "a"), rid("ConfigMap", "b")];
    let old = [m("ConfigMap", "a", &[]), m("ConfigMap", "b", &[])];

    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        PrunePolicy::Delete,
        &cfg,
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();

    let messages: Vec<&String> = result.failures.iter().map(|f| &f.message).collect();
    assert_eq!(messages.len(), 2);
    let explained: Vec<_> = messages
        .iter()
        .filter(|m| m.contains("may still finish"))
        .collect();
    assert_eq!(explained.len(), 1, "{messages:?}");
    assert!(
        explained[0].contains("Kix operator will try again"),
        "{messages:?}"
    );
    for m in &messages {
        assert!(!m.contains("--timeout"), "{m}");
        assert!(!m.contains("same command"), "{m}");
    }
}

/// An orphan that changed between the read and the delete stays on the
/// cluster, so the orphan it depends on is kept too.
#[tokio::test(start_paused = true)]
async fn a_changed_orphan_holds_back_what_it_needs() {
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.delete_behaviour(Behaviour::Now(Ok(Pruned::Changed(rid("ConfigMap", "cr")))));
    let cfg = config(quiet_watchdog());
    let orphans = [rid("ConfigMap", "cr"), rid("Secret", "needed")];
    let old = [
        m("ConfigMap", "cr", &["needed"]),
        m("Secret", "needed", &[]),
    ];

    run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        PrunePolicy::Delete,
        &cfg,
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();

    let calls = ops.calls();
    assert!(
        calls.contains(&Call::Delete(rid("ConfigMap", "cr"))),
        "{calls:?}"
    );
    assert!(
        !calls.contains(&Call::Delete(rid("Secret", "needed"))),
        "{calls:?}"
    );
}

/// An orphan already being deleted is waited for, and counts as pruned
/// once it is gone.
#[tokio::test(start_paused = true)]
async fn an_orphan_already_being_deleted_is_waited_for() {
    let manifests = vec![m("ConfigMap", "keep", &[])];
    let ops = Arc::new(ScriptedOps::new());
    ops.delete_behaviour(Behaviour::Now(Ok(Pruned::AlreadyDeleting {
        uid: None,
        finalizers: Vec::new(),
        since: None,
    })));
    let cfg = config(quiet_watchdog());
    let orphans = [rid("ConfigMap", "old")];
    let old = [m("ConfigMap", "old", &[])];

    let result = run_with_orphans(
        &ops,
        plan_of(&manifests),
        &orphans,
        &old,
        PrunePolicy::Delete,
        &cfg,
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();

    assert_eq!((result.pruned, result.failed), (1, 0));
    assert!(
        ops.calls()
            .contains(&Call::WaitGone(rid("ConfigMap", "old")))
    );
}

/// Under `OnErrorPolicy::Stop`, nodes still in flight finish and are
/// counted; nodes never admitted get a Cancelled verdict.
#[tokio::test(start_paused = true)]
async fn halt_on_first_failure_finishes_in_flight_and_cancels_the_rest() {
    let manifests = vec![
        m("ConfigMap", "bad", &[]),
        m("ConfigMap", "slow", &[]),
        m("ConfigMap", "later", &["slow"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("ConfigMap", "bad"),
        NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::Other("nope".into())))),
    );
    ops.script(
        rid("ConfigMap", "slow"),
        NodeScript::default().apply(Behaviour::After(secs(2), Ok(ApplyAction::Created))),
    );
    let rec = Arc::new(Recorder::default());
    let mut cfg = config(quiet_watchdog());
    cfg.on_error = OnErrorPolicy::Stop;

    let err = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap_err();

    let DeployError::NodesFailed { count, partial } = err else {
        panic!("expected NodesFailed, got {err}");
    };
    assert_eq!(count, 1);
    assert_eq!(partial.created, 1, "the in-flight node finished");
    assert_eq!(partial.cancelled, 1, "the never-admitted node is Cancelled");
    for name in ["bad", "slow", "later"] {
        assert_eq!(
            rec.terminal_count(&NodeId::Resource(rid("ConfigMap", name))),
            1,
            "{name}"
        );
    }
    assert!(rec.stopped().unwrap().starts_with("halt-on-first-failure"));
}

// Unchanged objects that something in the deploy depends on.

/// Return every `Failed` verdict as `(node, message)`.
fn failures(rec: &Recorder) -> Vec<(NodeId, String)> {
    rec.0
        .lock()
        .unwrap()
        .iter()
        .filter_map(|e| match e {
            DeployEvent::NodeStateChanged {
                node,
                verdict: Verdict::Failed { message },
                ..
            } => Some((node.clone(), message.clone())),
            _ => None,
        })
        .collect()
}

fn ready_starts(ops: &ScriptedOps) -> Vec<ResourceId> {
    ops.calls()
        .into_iter()
        .filter_map(|c| match c {
            Call::ReadyStart(rid) => Some(rid),
            _ => None,
        })
        .collect()
}

/// An unchanged Deployment that a changed object depends on is read before
/// the dependent runs, and counts as unchanged when it is ready.
#[tokio::test(start_paused = true)]
async fn an_unchanged_predecessor_is_checked_before_its_dependent_runs() {
    let manifests = vec![m("Deployment", "db", &[]), m("Deployment", "api", &["db"])];
    let ops = Arc::new(ScriptedOps::new());
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["db"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.unchanged, 1);
    assert_eq!(result.created, 1);
    assert_eq!(result.failed, 0);
    let check = ops.time_of(|c| *c == Call::ReadyEnd(rid("Deployment", "db")));
    let apply = ops.time_of(|c| *c == Call::ApplyStart(rid("Deployment", "api")));
    assert!(check.is_some() && check <= apply, "{:?}", ops.calls());
    assert!(
        ops.calls()
            .contains(&Call::Migrate(rid("Deployment", "db")))
    );
    assert!(failures(&rec).is_empty());
}

/// An unchanged Deployment that an earlier deploy left broken fails the
/// deploy on itself, with its own status, and its dependents are cancelled.
#[tokio::test(start_paused = true)]
async fn an_unchanged_predecessor_that_failed_fails_the_deploy_on_itself() {
    let manifests = vec![
        m("Deployment", "db", &[]),
        m("Deployment", "api", &["db"]),
        m("Deployment", "web", &["api"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "db"),
        NodeScript::default().ready(Behaviour::Now(Ready::Failed(
            "CrashLoopBackOff: back-off restarting failed container".into(),
        ))),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["db"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 1);
    assert_eq!(result.cancelled, 2);
    assert_eq!(result.unchanged, 0);
    assert!(!ops.calls().iter().any(|c| matches!(c, Call::ApplyStart(_))));
    assert!(
        !ops.calls()
            .contains(&Call::Migrate(rid("Deployment", "db")))
    );

    let failed = failures(&rec);
    assert_eq!(failed.len(), 1);
    let (node, message) = &failed[0];
    assert_eq!(*node, NodeId::Resource(rid("Deployment", "db")));
    assert_eq!(
        message,
        "CrashLoopBackOff: back-off restarting failed container. This deploy did not \
         change it. An earlier deploy or a change on the cluster left it like this. \
         Kix did not deploy the 2 objects that depend on it. Fix Deployment/db@default \
         and deploy again, or pass --on-error continue to deploy the objects that do \
         not depend on it."
    );
    for name in ["api", "web"] {
        let node = NodeId::Resource(rid("Deployment", name));
        let verdicts: Vec<Verdict> = rec
            .terminals()
            .into_iter()
            .filter(|(n, _)| *n == node)
            .map(|(_, v)| v)
            .collect();
        assert_eq!(
            verdicts,
            vec![Verdict::Cancelled {
                because: CancelReason::PredecessorFailed(rid("Deployment", "db")),
            }],
            "{name}"
        );
    }
    let message_of = |rec: &Recorder| failures(rec)[0].1.clone();

    // Without flags to name (the operator), the next step ends at "deploy again".
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "db"),
        NodeScript::default().ready(Behaviour::Now(Ready::Failed("CrashLoopBackOff".into()))),
    );
    let mut cfg = config(quiet_watchdog());
    cfg.names_flags = false;
    let rec = Arc::new(Recorder::default());
    let _ = run(
        &ops,
        plan_with_skips(&manifests, &["db"]),
        &cfg,
        rec.clone(),
    )
    .await;
    assert!(
        message_of(&rec).ends_with("Fix Deployment/db@default and deploy again."),
        "{}",
        message_of(&rec)
    );
    assert!(!message_of(&rec).contains("--on-error"));
}

/// Build an autoscaler of Deployment `target`.
fn autoscaler(name: &str, target: &str) -> Value {
    let mut v = m("HorizontalPodAutoscaler", name, &[target]);
    v["apiVersion"] = json!("autoscaling/v2");
    v["spec"] = json!({
        "scaleTargetRef": { "kind": "Deployment", "name": target },
        "maxReplicas": 3,
    });
    v
}

/// A changed autoscaler is applied although its unchanged Deployment is not
/// ready. The Deployment becomes ready because of that change, so the deploy
/// succeeds, and the object that needs both waits for the Deployment.
#[tokio::test(start_paused = true)]
async fn a_changed_autoscaler_is_applied_while_its_unchanged_target_is_not_ready() {
    let manifests = vec![
        m("Deployment", "web", &[]),
        autoscaler("web-hpa", "web"),
        m("ConfigMap", "after", &["web", "web-hpa"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "web"),
        NodeScript::default().ready(Behaviour::After(secs(60), Ready::Ready)),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["web"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!((result.created, result.failed), (2, 0));
    let hpa = ResourceId::from_value(&manifests[1]);
    let applied = ops
        .time_of(|c| *c == Call::ApplyStart(hpa.clone()))
        .unwrap();
    let ready = ops
        .time_of(|c| *c == Call::ReadyEnd(rid("Deployment", "web")))
        .unwrap();
    let after = ops
        .time_of(|c| *c == Call::ApplyStart(rid("ConfigMap", "after")))
        .unwrap();
    assert!(applied < ready && ready <= after, "{:?}", ops.calls());
}

/// The autoscaler is applied even when the Deployment never becomes ready.
/// The deploy still fails on the Deployment for the object that needs it.
#[tokio::test(start_paused = true)]
async fn a_target_that_stays_unready_does_not_hold_back_its_autoscaler() {
    let manifests = vec![
        m("Deployment", "web", &[]),
        autoscaler("web-hpa", "web"),
        m("ConfigMap", "after", &["web"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "web"),
        NodeScript::default().ready(Behaviour::Now(Ready::Failed("3/4 pods ready".into()))),
    );
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["web"]),
        &config(quiet_watchdog()),
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();
    assert_eq!((result.created, result.failed, result.cancelled), (1, 1, 1));
}

/// A deploy that changes only the autoscaler still fails when the Deployment
/// it scales does not run, and it applies the autoscaler all the same.
#[tokio::test(start_paused = true)]
async fn a_deploy_of_an_autoscaler_reports_a_target_that_does_not_run() {
    let manifests = vec![m("Deployment", "web", &[]), autoscaler("web-hpa", "web")];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "web"),
        NodeScript::default().ready(Behaviour::Now(Ready::Failed("CrashLoopBackOff".into()))),
    );
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["web"]),
        &config(quiet_watchdog()),
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();
    assert_eq!((result.created, result.failed, result.cancelled), (1, 1, 0));
}

/// A plan of the autoscaler alone holds the Deployment it scales.
#[test]
fn a_plan_of_an_autoscaler_holds_its_unchanged_target() {
    let manifests = vec![
        m("Deployment", "web", &[]),
        autoscaler("web-hpa", "web"),
        m("ConfigMap", "other", &[]),
    ];
    let mut plan = plan_with_skips(&manifests, &["web"]);
    let hpa = NodeId::Resource(ResourceId::from_value(&manifests[1]));
    let left = plan.retain_closure(&HashSet::from([hpa]), |_| &[]);
    let left: Vec<&NodeId> = left.iter().map(|n| &n.id).collect();
    assert_eq!(left, [&NodeId::Resource(rid("ConfigMap", "other"))]);
}

/// An autoscaler waits for a Deployment that the same deploy changes, and an
/// object that names the Deployment in any other way waits for it too.
#[tokio::test(start_paused = true)]
async fn an_autoscaler_waits_for_a_target_the_deploy_changes() {
    let manifests = vec![m("Deployment", "web", &[]), autoscaler("web-hpa", "web")];
    assert_eq!(plan_of(&manifests).edges.len(), 1);
    assert_eq!(plan_with_skips(&manifests, &["web"]).edges.len(), 0);
    let service = vec![
        m("Deployment", "web", &[]),
        m("Service", "web-svc", &["web"]),
    ];
    assert_eq!(plan_with_skips(&service, &["web"]).edges.len(), 1);
}

/// With `check_unchanged` off (the operator repairing a running build) an
/// unchanged predecessor is ready without a task, as before.
#[tokio::test(start_paused = true)]
async fn without_check_unchanged_a_predecessor_is_not_read() {
    let manifests = vec![m("Deployment", "db", &[]), m("Deployment", "api", &["db"])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "db"),
        NodeScript::default().ready(Behaviour::Now(Ready::Failed("CrashLoopBackOff".into()))),
    );
    let mut cfg = config(quiet_watchdog());
    cfg.check_unchanged = false;
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["db"]),
        &cfg,
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.unchanged, 1);
    assert_eq!(result.created, 1);
    assert_eq!(ready_starts(&ops), vec![rid("Deployment", "api")]);
}

/// The consequence counts only dependents that had work to do. Unchanged
/// dependents were never going to be deployed, so they do not count, and
/// with none of the others nothing is said.
#[tokio::test(start_paused = true)]
async fn the_consequence_counts_only_dependents_with_work() {
    let manifests = vec![
        m("Deployment", "operator", &[]),
        m("Deployment", "cr1", &["operator"]),
        m("Deployment", "cr2", &["operator"]),
        m("Deployment", "changed", &["cr1"]),
    ];
    let failing = || {
        let ops = Arc::new(ScriptedOps::new());
        ops.script(
            rid("Deployment", "operator"),
            NodeScript::default().ready(Behaviour::Now(Ready::Failed("CrashLoopBackOff".into()))),
        );
        ops
    };
    let rec = Arc::new(Recorder::default());
    let result = run(
        &failing(),
        plan_with_skips(&manifests, &["operator", "cr1", "cr2"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.cancelled, 3);
    let message = failures(&rec)[0].1.clone();
    assert!(
        message.contains("Kix did not deploy the object that depends on it."),
        "{message}"
    );

    // A failed apply whose only dependents are unchanged says nothing about
    // them: Kix was never going to deploy them.
    let manifests = vec![m("ConfigMap", "bad", &[]), m("Deployment", "cr", &["bad"])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("ConfigMap", "bad"),
        NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::Other("nope".into())))),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["cr"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.cancelled, 1);
    let message = failures(&rec)[0].1.clone();
    assert!(!message.contains("Kix did not deploy"), "{message}");
}

/// The next step after a failed import marker names its import target,
/// since the marker itself is fine.
#[tokio::test(start_paused = true)]
async fn the_next_step_names_the_target_of_a_marker() {
    let mut marker = m(lifecycle::PACKAGE_INSTANCE_KIND, "secret-ref-x", &[]);
    marker["metadata"]["annotations"][keys::MODE] = json!("import");
    marker["metadata"]["annotations"][keys::IMPORT_KIND] = json!("Secret");
    marker["metadata"]["annotations"][keys::IMPORT_API_VERSION] = json!("v1");
    marker["metadata"]["annotations"][keys::IMPORT_NAME] = json!("x");
    let manifests = vec![marker, m("Deployment", "api", &["secret-ref-x"])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid(lifecycle::PACKAGE_INSTANCE_KIND, "secret-ref-x"),
        NodeScript::default().ready(Behaviour::Now(Ready::Failed(
            "import target Secret/x not found".into(),
        ))),
    );
    let rec = Arc::new(Recorder::default());
    let _ = run(
        &ops,
        plan_with_skips(&manifests, &["secret-ref-x"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await;
    let failed = failures(&rec);
    assert_eq!(failed.len(), 1, "{failed:?}");
    assert!(
        failed[0]
            .1
            .contains("Fix Secret/x@default, or whatever creates it, and deploy again"),
        "{}",
        failed[0].1
    );
}

/// Build a live Job whose run is still in progress.
fn running_job(name: &str) -> Value {
    let mut job = live_job_named(name, false);
    job["status"] = json!({ "active": 1 });
    job
}

/// An unchanged Job still running from an earlier deploy holds back what
/// depends on it. When the run then fails, the message gives the Job's own
/// next step, once.
#[tokio::test(start_paused = true)]
async fn a_running_unchanged_job_holds_back_its_dependents() {
    let manifests = vec![
        m("Job", "migrate", &[]),
        m("Deployment", "api", &["migrate"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Job", "migrate"),
        NodeScript::default()
            .live(Behaviour::Now(Ok(Some(running_job("migrate")))))
            .ready(Behaviour::After(
                secs(5),
                Ready::Failed("JobBackoffExceeded: 1 failed".into()),
            )),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["migrate"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 1);
    assert_eq!(result.cancelled, 1);
    assert!(
        !ops.calls()
            .contains(&Call::ApplyStart(rid("Deployment", "api")))
    );
    let message = failures(&rec)[0].1.clone();
    assert!(
        message.contains("This deploy did not change it"),
        "{message}"
    );
    assert_eq!(
        message
            .matches("Change an input, or delete the Job with kubectl and deploy again")
            .count(),
        1,
        "{message}"
    );
    assert!(!message.contains("--on-error continue"), "{message}");
}

/// A running unchanged Job that nothing in the deploy depends on is not
/// waited for, and neither is a finished one that something depends on.
#[tokio::test(start_paused = true)]
async fn an_unchanged_job_is_waited_for_only_while_it_runs_and_something_depends_on_it() {
    let manifests = vec![
        m("Job", "lone", &[]),
        m("Job", "done", &[]),
        m("Deployment", "api", &["done"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Job", "lone"),
        NodeScript::default().live(Behaviour::Now(Ok(Some(running_job("lone"))))),
    );
    ops.script(
        rid("Job", "done"),
        NodeScript::default().live(Behaviour::Now(Ok(Some(live_job_named("done", false))))),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["lone", "done"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 0);
    assert_eq!(result.unchanged, 2);
    assert_eq!(ready_starts(&ops), vec![rid("Deployment", "api")]);
}

/// The check walks through unchanged nodes: both unchanged Deployments
/// under a changed one are read. An unchanged object with no dependents in
/// the deploy, and one that depends on the changed object, are not.
#[tokio::test(start_paused = true)]
async fn unchanged_nodes_are_checked_through_other_unchanged_nodes() {
    let manifests = vec![
        m("Deployment", "a", &[]),
        m("Deployment", "b", &["a"]),
        m("Deployment", "c", &["b"]),
        m("Deployment", "below", &["c"]),
        m("Deployment", "lone", &[]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["a", "b", "below", "lone"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.unchanged, 4);
    assert_eq!(result.created, 1);
    let mut checked = ready_starts(&ops);
    checked.retain(|r| r.name != "c");
    checked.sort_by(|x, y| x.name.cmp(&y.name));
    assert_eq!(
        checked,
        vec![rid("Deployment", "a"), rid("Deployment", "b")]
    );
    for name in ["a", "b", "below", "lone"] {
        assert!(
            ops.calls()
                .contains(&Call::Migrate(rid("Deployment", name))),
            "{name} is stamped"
        );
    }
}

/// A kind whose readiness is immediate is ready at once when unchanged, with
/// no read of the live object.
#[tokio::test(start_paused = true)]
async fn an_unchanged_immediate_kind_is_not_read() {
    let manifests = vec![m("ConfigMap", "cm", &[]), m("Deployment", "d", &["cm"])];
    let ops = Arc::new(ScriptedOps::new());
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["cm"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.unchanged, 1);
    assert_eq!(result.created, 1);
    let cm = rid("ConfigMap", "cm");
    assert!(!ops.calls().contains(&Call::ReadyStart(cm.clone())));
    assert!(!ops.calls().contains(&Call::GetLive(cm.clone())));
    assert!(ops.calls().contains(&Call::Migrate(cm)));
}

/// An Ingress waits only when it has a readiness rule, both when the deploy
/// applies it and when it is unchanged and another object depends on it.
#[tokio::test(start_paused = true)]
async fn an_ingress_is_waited_for_only_with_a_rule() {
    let ingress = |rule: Option<&str>| {
        let mut v = m("Ingress", "web", &[]);
        v["apiVersion"] = json!("networking.k8s.io/v1");
        if let Some(rule) = rule {
            v["metadata"]["annotations"][keys::READINESS] = json!(rule);
        }
        v
    };
    let address = r#"{"path":"/status/loadBalancer/ingress","present":true}"#;
    for (rule, waits) in [
        (None, false),
        (Some(r#"{"unknown":true}"#), false),
        (Some(address), true),
    ] {
        for skip in [&[][..], &["web"][..]] {
            let manifests = vec![ingress(rule), m("Deployment", "d", &["web"])];
            let web = ResourceId::from_value(&manifests[0]);
            let ops = Arc::new(ScriptedOps::new());
            run(
                &ops,
                plan_with_skips(&manifests, skip),
                &config(quiet_watchdog()),
                Arc::new(Recorder::default()),
            )
            .await
            .unwrap();
            assert_eq!(
                ready_starts(&ops).contains(&web),
                waits,
                "rule {rule:?}, unchanged {skip:?}"
            );
        }
    }
}

/// An unchanged CRD is checked like any other predecessor but does not hold
/// its dependents for a discovery refresh: its kinds were served before the
/// run began.
#[tokio::test(start_paused = true)]
async fn an_unchanged_crd_does_not_trigger_rediscovery() {
    let manifests = vec![
        m("CustomResourceDefinition", "widgets", &[]),
        m("Deployment", "d", &["widgets"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["widgets"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.unchanged, 1);
    assert_eq!(result.created, 1);
    assert_eq!(
        ready_starts(&ops),
        vec![
            rid("CustomResourceDefinition", "widgets"),
            rid("Deployment", "d")
        ]
    );
    assert!(!ops.calls().contains(&Call::RediscoverStart));
}

/// A dry run reads nothing for an unchanged predecessor.
#[tokio::test(start_paused = true)]
async fn a_dry_run_reads_nothing_for_an_unchanged_predecessor() {
    let manifests = vec![m("Deployment", "db", &[]), m("Deployment", "api", &["db"])];
    let ops = Arc::new(ScriptedOps::new());
    ops.set_dry_run(true);
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["db"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.unchanged, 1);
    assert_eq!(result.created, 1);
    assert!(ready_starts(&ops).is_empty());
    assert!(
        !ops.calls()
            .contains(&Call::GetLive(rid("Deployment", "db")))
    );
}

/// A plan with nothing to apply waits on nothing.
#[tokio::test(start_paused = true)]
async fn a_plan_of_only_unchanged_nodes_waits_on_nothing() {
    let manifests = vec![m("Deployment", "a", &[]), m("Deployment", "b", &["a"])];
    let ops = Arc::new(ScriptedOps::new());
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["a", "b"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.unchanged, 2);
    assert!(ready_starts(&ops).is_empty());
    assert!(!ops.calls().iter().any(|c| matches!(c, Call::GetLive(_))));
}

/// Every failure says how many objects were not deployed because they
/// depend on it, in the singular for one and with the count otherwise, and
/// says nothing when nothing depended on it.
#[tokio::test(start_paused = true)]
async fn a_failure_says_how_many_dependents_were_not_deployed() {
    async fn message_of(manifests: &[Value]) -> String {
        let ops = Arc::new(ScriptedOps::new());
        ops.script(
            rid("ConfigMap", "bad"),
            NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::Other("nope".into())))),
        );
        let rec = Arc::new(Recorder::default());
        let _ = run(
            &ops,
            plan_of(manifests),
            &config(quiet_watchdog()),
            rec.clone(),
        )
        .await;
        let failed = failures(&rec);
        assert_eq!(failed.len(), 1);
        failed[0].1.clone()
    }

    let none = message_of(&[m("ConfigMap", "bad", &[])]).await;
    assert!(none.contains("`nope`"), "{none}");
    assert!(!none.contains("Kix did not deploy"), "{none}");

    let one = message_of(&[m("ConfigMap", "bad", &[]), m("ConfigMap", "x", &["bad"])]).await;
    assert_eq!(
        one,
        with_sentence(&none, "Kix did not deploy the object that depends on it.")
    );

    let three = message_of(&[
        m("ConfigMap", "bad", &[]),
        m("ConfigMap", "x", &["bad"]),
        m("ConfigMap", "y", &["bad"]),
        m("ConfigMap", "z", &["x"]),
    ])
    .await;
    assert_eq!(
        three,
        with_sentence(&none, "Kix did not deploy the 3 objects that depend on it.")
    );
}

#[test]
fn with_sentence_closes_the_message_first() {
    assert_eq!(with_sentence("no progress", "Next."), "no progress. Next.");
    assert_eq!(with_sentence("done. ", "Next."), "done. Next.");
}

// Property tests over generated DAGs and outcomes.

#[derive(Debug, Clone, Copy)]
enum Outcome {
    Ok,
    /// Applies after 1 to 3 virtual seconds. Far below the 30s abort
    /// bound the case runs with, so a Slow node never looks like a hang.
    Slow,
    Fail,
    Hang,
    /// Applies, then readiness fails.
    ReadyFail,
    /// Applies, then readiness never answers.
    ReadyHang,
}

#[derive(Debug, Clone)]
struct Case {
    n: usize,
    /// `edges[j]` holds the predecessors of node `j` (all `< j`).
    preds: Vec<Vec<usize>>,
    outcomes: Vec<Outcome>,
    /// Whether the node has a readiness wait (Deployment) or not
    /// (ConfigMap).
    polled: Vec<bool>,
}

fn case_strategy() -> impl proptest::strategy::Strategy<Value = Case> {
    use proptest::prelude::*;
    (1usize..=24).prop_flat_map(|n| {
        let preds = (0..n)
            .map(|j| proptest::collection::vec(any::<bool>(), j))
            .collect::<Vec<_>>();
        let outcome = prop_oneof![
            6 => Just(Outcome::Ok),
            3 => Just(Outcome::Slow),
            2 => Just(Outcome::Fail),
            1 => Just(Outcome::Hang),
            1 => Just(Outcome::ReadyFail),
            1 => Just(Outcome::ReadyHang),
        ];
        (
            preds,
            proptest::collection::vec(outcome, n),
            proptest::collection::vec(any::<bool>(), n),
        )
            .prop_map(move |(mask, outcomes, polled)| Case {
                n,
                preds: mask
                    .into_iter()
                    .map(|row| {
                        row.into_iter()
                            .enumerate()
                            .filter(|(_, b)| *b)
                            .map(|(i, _)| i)
                            .collect()
                    })
                    .collect(),
                outcomes,
                polled,
            })
    })
}

/// Return true if node `j` requires readiness polling (`Deployment`).
fn polled(case: &Case, j: usize) -> bool {
    case.polled[j] || matches!(case.outcomes[j], Outcome::ReadyFail | Outcome::ReadyHang)
}

fn case_manifests(case: &Case) -> Vec<Value> {
    (0..case.n)
        .map(|j| {
            let kind = if polled(case, j) {
                "Deployment"
            } else {
                "ConfigMap"
            };
            let deps: Vec<String> = case.preds[j].iter().map(|i| format!("n{i}")).collect();
            let deps: Vec<&str> = deps.iter().map(String::as_str).collect();
            m(kind, &format!("n{j}"), &deps)
        })
        .collect()
}

fn node_rid(case: &Case, j: usize) -> ResourceId {
    let kind = if polled(case, j) {
        "Deployment"
    } else {
        "ConfigMap"
    };
    rid(kind, &format!("n{j}"))
}

/// What the engine must do with each node, derived from the case alone.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Fate {
    Ready,
    Failed,
    /// A predecessor failed or was cancelled: cascade-cancelled, terminal.
    Cancelled,
    /// Ran and never finished. Cancelled by the watchdog's abort.
    Hung,
    /// Waits on a hung ancestor with no failed one: never admitted.
    /// Cancelled when the run stops.
    Pending,
}

fn fates(case: &Case) -> Vec<Fate> {
    let mut out = Vec::with_capacity(case.n);
    for j in 0..case.n {
        let preds: Vec<Fate> = case.preds[j].iter().map(|&i| out[i]).collect();
        let fate = if preds
            .iter()
            .any(|f| matches!(f, Fate::Failed | Fate::Cancelled))
        {
            Fate::Cancelled
        } else if preds
            .iter()
            .any(|f| matches!(f, Fate::Hung | Fate::Pending))
        {
            Fate::Pending
        } else {
            match case.outcomes[j] {
                Outcome::Ok | Outcome::Slow => Fate::Ready,
                Outcome::Fail | Outcome::ReadyFail => Fate::Failed,
                Outcome::Hang | Outcome::ReadyHang => Fate::Hung,
            }
        };
        out.push(fate);
    }
    out
}

fn check_case(case: Case) -> Result<(), proptest::test_runner::TestCaseError> {
    use proptest::prop_assert;
    use proptest::prop_assert_eq;

    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .start_paused(true)
        .build()
        .unwrap();
    // The fake stamps its log with tokio's (paused) clock.
    let _enter = rt.enter();
    let ops = Arc::new(ScriptedOps::new());
    for j in 0..case.n {
        let apply = match case.outcomes[j] {
            Outcome::Ok | Outcome::ReadyFail | Outcome::ReadyHang => {
                Behaviour::Now(Ok(ApplyAction::Created))
            }
            Outcome::Slow => Behaviour::After(secs(1 + (j as u64 % 3)), Ok(ApplyAction::Created)),
            Outcome::Fail => Behaviour::Now(Err(ApplyFailure::Other(format!("n{j} failed")))),
            Outcome::Hang => Behaviour::Hang,
        };
        let ready = match case.outcomes[j] {
            Outcome::ReadyFail => Behaviour::Now(Ready::Failed(format!("n{j} not ready"))),
            Outcome::ReadyHang => Behaviour::Hang,
            _ => Behaviour::Now(Ready::Ready),
        };
        ops.script(
            node_rid(&case, j),
            NodeScript::default().apply(apply).ready(ready),
        );
    }
    let cfg = config(StallPolicy {
        warn_after: secs(10),
        abort_after: Some(secs(30)),
    });
    let manifests = case_manifests(&case);
    let plan = plan_of(&manifests);
    let rec = Arc::new(Recorder::default());
    let outcome = rt.block_on(tokio::time::timeout(
        secs(3600),
        run_scripted(
            ops.clone(),
            plan,
            &[],
            &[],
            Ending::Finalize(PrunePolicy::WarnOnly),
            &cfg,
            rec.clone(),
        ),
    ));
    let outcome = match outcome {
        Ok(o) => o,
        Err(_) => return Err(proptest::test_runner::TestCaseError::fail("engine parked")),
    };

    // A node scripted to hang only hangs if it runs; one behind a failed
    // predecessor is cancelled instead.
    let fates = fates(&case);
    let any_hang = fates.iter().any(|f| matches!(f, Fate::Hung));
    let result = match (&outcome, any_hang) {
        (Ok(r), false) => r.clone(),
        (Err(DeployError::Cancelled { partial, reason }), true) => {
            prop_assert!(reason.starts_with("no progress"), "{reason}");
            partial.clone()
        }
        (other, _) => {
            return Err(proptest::test_runner::TestCaseError::fail(format!(
                "unexpected outcome {other:?} (any_hang={any_hang})"
            )));
        }
    };

    let calls = ops.log();
    let started: HashSet<ResourceId> = calls
        .iter()
        .filter_map(|l| match &l.call {
            Call::ApplyStart(r) => Some(r.clone()),
            _ => None,
        })
        .collect();
    let mut expected = DeployResult::default();
    for (j, fate) in fates.iter().enumerate() {
        let r = node_rid(&case, j);
        match fate {
            Fate::Ready => {
                expected.created += 1;
                prop_assert!(started.contains(&r), "n{j} never ran");
            }
            Fate::Failed => {
                expected.failed += 1;
                prop_assert!(started.contains(&r), "n{j} never ran");
            }
            Fate::Hung => {
                expected.cancelled += 1;
                prop_assert!(started.contains(&r), "n{j} never ran");
            }
            Fate::Cancelled => {
                expected.cancelled += 1;
                prop_assert!(
                    !started.contains(&r),
                    "n{j} ran despite a failed predecessor"
                );
            }
            Fate::Pending => {
                expected.cancelled += 1;
                prop_assert!(!started.contains(&r), "n{j} ran despite a hung predecessor");
            }
        }
        // Exactly one terminal verdict per node, whatever stopped the run.
        let node = NodeId::Resource(r);
        prop_assert_eq!(
            rec.terminal_count(&node),
            1,
            "n{} ({:?}) terminal verdicts: {:?}",
            j,
            fates[j],
            rec.terminals()
                .into_iter()
                .filter(|(n, _)| *n == node)
                .collect::<Vec<_>>()
        );
    }
    // The counts are a pure function of the case and add up to the plan.
    prop_assert_eq!(
        result.created,
        expected.created,
        "created: {:?} vs fates {:?}",
        result,
        fates
    );
    prop_assert_eq!(
        result.failed,
        expected.failed,
        "failed: {:?} vs fates {:?}",
        result,
        fates
    );
    prop_assert_eq!(
        result.cancelled,
        expected.cancelled,
        "cancelled: {:?} vs fates {:?}",
        result,
        fates
    );
    prop_assert_eq!(result.configured + result.unchanged + result.pruned, 0);
    prop_assert_eq!(total(&result), case.n);

    // Ordering: a node starts only after every predecessor is done. Log
    // position, not virtual time: most nodes finish at t=0, where a time
    // comparison proves nothing.
    let index_of = |call: &Call| calls.iter().position(|l| l.call == *call);
    for j in 0..case.n {
        let r = node_rid(&case, j);
        let Some(start) = index_of(&Call::ApplyStart(r)) else {
            continue;
        };
        for &i in &case.preds[j] {
            let p = node_rid(&case, i);
            let done = index_of(&Call::ReadyEnd(p.clone()))
                .or_else(|| index_of(&Call::ApplyEnd(p.clone())))
                .expect("predecessor of a started node finished");
            prop_assert!(
                start > done,
                "n{j} started (log #{start}) before n{i} finished (log #{done})"
            );
        }
    }
    Ok(())
}

proptest::proptest! {
    #![proptest_config(proptest::test_runner::Config { cases: 96, .. Default::default() })]
    #[test]
    fn random_dags_reach_terminal_verdicts_in_order(case in case_strategy()) {
        check_case(case)?;
    }
}

/// A field the server did not keep is a warning event. The node is still
/// ready and the run succeeds.
#[tokio::test(start_paused = true)]
async fn fields_the_server_did_not_keep_warn_and_the_run_goes_on() {
    use crate::cluster::kept::{NotKept, NotKeptField};
    let manifests = vec![m("Widget", "w", &[]), m("ConfigMap", "cm", &[])];
    let pruned = vec![NotKeptField {
        path: "$.spec.colour".into(),
        change: NotKept::Dropped,
        sent: json!("red"),
        stored: None,
    }];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Widget", "w"),
        NodeScript::default().not_kept(pruned.clone()),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_of(&manifests),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!((result.created, result.failed), (2, 0));
    let warned: Vec<(ResourceId, Vec<NotKeptField>)> = rec
        .0
        .lock()
        .unwrap()
        .iter()
        .filter_map(|e| match e {
            DeployEvent::FieldsNotKept { resource, fields } => {
                Some((resource.clone(), fields.clone()))
            }
            _ => None,
        })
        .collect();
    assert_eq!(warned, vec![(rid("Widget", "w"), pruned)]);
}

/// Return the `DeletionUnfinished` detail of the failed event of `node`, if
/// its failure carried one.
fn deletion_detail(rec: &Recorder, node: &ResourceId) -> Option<NodeDetail> {
    rec.0.lock().unwrap().iter().find_map(|e| match e {
        DeployEvent::NodeStateChanged {
            node: NodeId::Resource(r),
            verdict: Verdict::Failed { .. },
            detail: Some(d @ NodeDetail::DeletionUnfinished { .. }),
            ..
        } if r == node => Some(d.clone()),
        _ => None,
    })
}

fn stuck(finalizer: &str) -> crate::cluster::readiness::Stuck {
    crate::cluster::readiness::Stuck {
        elapsed: secs(180),
        finalizers: vec![finalizer.into()],
        controllers: Vec::new(),
    }
}

/// A Deployment `operator` whose one pod is not ready.
fn operator_not_ready() -> (Value, NodeScript) {
    let mut operator = m("Deployment", "operator", &[]);
    operator["apiVersion"] = json!("apps/v1");
    let live = NodeScript::default().live(Behaviour::Now(Ok(Some(json!({
        "apiVersion": "apps/v1",
        "kind": "Deployment",
        "metadata": { "name": "operator", "namespace": "default", "generation": 1 },
        "spec": { "replicas": 1 },
        "status": { "observedGeneration": 1, "replicas": 1, "readyReplicas": 0 },
    })))));
    (operator, live)
}

/// An apply onto an object being deleted whose delete does not finish names
/// the controller its kind names, and carries the delete's detail. An object
/// that needs the same workload through `requires:` names no controller and
/// still carries the detail.
#[tokio::test(start_paused = true)]
async fn a_stuck_apply_names_the_controller_and_carries_the_detail() {
    let (operator, operator_live) = operator_not_ready();
    let operator_rid = ResourceId::from_value(&operator);
    let with_deps = |name: &str, deps: &str| {
        let mut v = m("ConfigMap", name, &[]);
        v["metadata"]["annotations"][keys::DEPENDS_ON] = json!(deps);
        v
    };
    let manifests = vec![
        operator,
        with_deps("cr", "controller:h_operator"),
        with_deps("plain", "requires:h_operator"),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(operator_rid.clone(), operator_live);
    for name in ["cr", "plain"] {
        ops.script(
            rid("ConfigMap", name),
            NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::StillBeingDeleted(
                stuck("example.com/hold"),
            )))),
        );
    }
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_of(&manifests),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 2);

    let Some(NodeDetail::DeletionUnfinished {
        elapsed,
        finalizers,
        controllers,
        message,
    }) = deletion_detail(&rec, &rid("ConfigMap", "cr"))
    else {
        panic!("no deletion detail for cr");
    };
    assert_eq!(elapsed, secs(180));
    assert_eq!(finalizers, ["example.com/hold"]);
    assert_eq!(controllers.len(), 1);
    assert_eq!(controllers[0].id, operator_rid);
    assert!(matches!(
        controllers[0].state,
        crate::cluster::readiness::ControllerState::NotReady(_)
    ));
    assert!(message.starts_with("[K2794] "), "{message}");
    assert!(
        message.contains("ConfigMap controller Deployment.apps/operator@default is not ready ("),
        "{message}"
    );
    assert!(message.contains("already being deleted"), "{message}");

    let Some(NodeDetail::DeletionUnfinished {
        controllers,
        message,
        ..
    }) = deletion_detail(&rec, &rid("ConfigMap", "plain"))
    else {
        panic!("no deletion detail for plain");
    };
    assert!(controllers.is_empty());
    assert!(!message.contains("ConfigMap controller"), "{message}");
}

/// A Job run again whose old object does not go names the controller its
/// kind names, keeps the rerun prefix in the message and the detail, and
/// fails the node. Any other recreate failure still carries `apply_failed`.
#[tokio::test(start_paused = true)]
async fn a_stuck_recreate_names_the_controller() {
    let (operator, operator_live) = operator_not_ready();
    let operator_rid = ResourceId::from_value(&operator);
    let mut job = rerun_m("Job", "probe", &[]);
    job["metadata"]["annotations"][keys::DEPENDS_ON] = json!("controller:h_operator");
    let ops = Arc::new(ScriptedOps::new());
    ops.script(operator_rid.clone(), operator_live);
    ops.script(
        rid("Job", "probe"),
        NodeScript::default()
            .live(Behaviour::Now(Ok(Some(live_job(false)))))
            .recreate(Behaviour::Now(Err(ApplyFailure::StillBeingDeleted(stuck(
                "example.com/hold",
            ))))),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_of(&[operator, job]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 1);
    let Some(NodeDetail::DeletionUnfinished {
        controllers,
        message,
        ..
    }) = deletion_detail(&rec, &rid("Job", "probe"))
    else {
        panic!("no deletion detail for the Job");
    };
    assert_eq!(controllers.len(), 1);
    assert!(message.starts_with("rerun ("), "{message}");
    assert!(
        message.contains("Job controller Deployment.apps/operator@default is not ready ("),
        "{message}"
    );
    assert_eq!(result.failures[0].message, message);

    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Job", "probe"),
        NodeScript::default()
            .live(Behaviour::Now(Ok(Some(live_job(false)))))
            .recreate(Behaviour::Now(Err(ApplyFailure::Other("boom".into())))),
    );
    let rec = Arc::new(Recorder::default());
    run(
        &ops,
        plan_of(&[rerun_m("Job", "probe", &[])]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert!(deletion_detail(&rec, &rid("Job", "probe")).is_none());
}

/// A stuck prune delete carries the delete's detail with the controller, and
/// one that names none carries an empty list.
#[tokio::test(start_paused = true)]
async fn a_stuck_prune_carries_the_deletion_detail() {
    use crate::cluster::readiness::Deletion;
    let (operator, operator_live) = operator_not_ready();
    let operator_rid = ResourceId::from_value(&operator);
    let with_deps = |name: &str, deps: &str| {
        let mut v = m("ConfigMap", name, &[]);
        v["metadata"]["annotations"][keys::DEPENDS_ON] = json!(deps);
        v
    };
    let old = [
        with_deps("cr", "controller:h_operator"),
        with_deps("plain", ""),
        operator,
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(operator_rid.clone(), operator_live);
    for name in ["cr", "plain"] {
        ops.gone_behaviour(
            rid("ConfigMap", name),
            None,
            Behaviour::Now(Ok(Deletion::Stuck(stuck("example.com/hold")))),
        );
    }
    let rec = Arc::new(Recorder::default());
    run_with_orphans(
        &ops,
        plan_of(&[m("ConfigMap", "keep", &[])]),
        &[
            rid("ConfigMap", "cr"),
            rid("ConfigMap", "plain"),
            operator_rid.clone(),
        ],
        &old,
        PrunePolicy::Delete,
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    let Some(NodeDetail::DeletionUnfinished { controllers, .. }) =
        deletion_detail(&rec, &rid("ConfigMap", "cr"))
    else {
        panic!("no deletion detail for cr");
    };
    assert_eq!(controllers.len(), 1);
    assert_eq!(controllers[0].id, operator_rid);
    let Some(NodeDetail::DeletionUnfinished { controllers, .. }) =
        deletion_detail(&rec, &rid("ConfigMap", "plain"))
    else {
        panic!("no deletion detail for plain");
    };
    assert!(controllers.is_empty());
}

/// A prune delete that waits is reported by the watchdog in the `deletion`
/// phase, with what it waits for and the budget, and stops being reported
/// once the object is gone.
#[tokio::test(start_paused = true)]
async fn a_slow_prune_delete_is_reported_while_it_waits() {
    use crate::cluster::readiness::Deletion;
    let ops = Arc::new(ScriptedOps::new());
    ops.gone_behaviour(
        rid("ConfigMap", "slow"),
        Some("being deleted, waiting for example.com/hold"),
        Behaviour::After(secs(100), Ok(Deletion::Gone)),
    );
    let rec = Arc::new(Recorder::default());
    let cfg = config(StallPolicy {
        warn_after: secs(30),
        abort_after: None,
    });
    let result = run_with_orphans(
        &ops,
        plan_of(&[m("ConfigMap", "keep", &[])]),
        &[rid("ConfigMap", "slow")],
        &[m("ConfigMap", "slow", &[])],
        PrunePolicy::Delete,
        &cfg,
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!((result.pruned, result.failed), (1, 0));
    let waits: Vec<(Phase, Option<String>, Option<Duration>)> = rec
        .0
        .lock()
        .unwrap()
        .iter()
        .filter_map(|e| match e {
            DeployEvent::Waiting {
                node: NodeId::Resource(r),
                phase,
                status,
                budget,
                ..
            } if *r == rid("ConfigMap", "slow") => Some((*phase, status.clone(), *budget)),
            _ => None,
        })
        .collect();
    assert!(!waits.is_empty(), "no waiting line for the delete");
    // The wait reads the object every few seconds, so it is never a stall.
    assert!(
        !rec.0
            .lock()
            .unwrap()
            .iter()
            .any(|e| matches!(e, DeployEvent::Stalled { .. })),
        "a delete wait that reads the object was reported as a stall"
    );
    assert!(
        waits
            .iter()
            .all(|(phase, status, budget)| *phase == Phase::Deletion
                && status.as_deref() == Some("being deleted, waiting for example.com/hold")
                && *budget == Some(secs(300))),
        "{waits:?}"
    );
    // Nothing waits once the delete is done.
    let last_wait = rec
        .0
        .lock()
        .unwrap()
        .iter()
        .rposition(|e| matches!(e, DeployEvent::Waiting { .. }));
    let ready = rec.0.lock().unwrap().iter().position(|e| {
        matches!(e, DeployEvent::NodeStateChanged { node: NodeId::Resource(r), verdict: Verdict::Ready, .. } if *r == rid("ConfigMap", "slow"))
    });
    assert!(last_wait < ready, "{last_wait:?} {ready:?}");
}

/// A node the run applied that then fails readiness counts as failed, and
/// also as applied then not ready. An apply the API server refused and an
/// unchanged node that is not ready count only as failed.
#[tokio::test(start_paused = true)]
async fn an_applied_node_that_is_not_ready_is_counted_as_written() {
    let manifests = vec![
        m("Deployment", "stuck", &[]),
        m("Deployment", "refused", &[]),
        m("Deployment", "old", &[]),
        m("Deployment", "web", &["old"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "stuck"),
        NodeScript::default().ready(Behaviour::Now(Ready::TimedOut)),
    );
    ops.script(
        rid("Deployment", "refused"),
        NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::Other("boom".into())))),
    );
    ops.script(
        rid("Deployment", "old"),
        NodeScript::default().ready(Behaviour::Now(Ready::Failed("CrashLoopBackOff".into()))),
    );
    let mut cfg = config(quiet_watchdog());
    cfg.on_error = OnErrorPolicy::Continue;
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["old"]),
        &cfg,
        Arc::new(NullObserver),
    )
    .await
    .unwrap();

    assert_eq!(result.failed, 3, "{result:?}");
    assert_eq!(result.failed_after_apply, 1, "{result:?}");
}

/// A fresh deploy of the rendered external-secrets build finishes. The
/// webhook pods become ready only once the cert-controller runs, because the
/// cert-controller writes their certificate, and the cert-controller requires
/// the webhook configurations. An apply dependency from a configuration to the
/// webhook's Service, which waits on the webhook pods, would close that loop
/// through readiness, and the deploy would hang.
#[tokio::test(start_paused = true)]
async fn a_fresh_external_secrets_deploy_finishes() {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/operator-graphs/external-secrets.json");
    let manifests: Vec<Value> =
        serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let webhook = ResourceId::new(
        "apps",
        "Deployment",
        "external-secrets",
        "external-secrets-webhook",
    );
    let cert_controller = ResourceId::new(
        "apps",
        "Deployment",
        "external-secrets",
        "external-secrets-cert-controller",
    );
    let certificate = Gate::new();
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        webhook.clone(),
        NodeScript::default().ready(Behaviour::Gate(certificate.clone(), Ready::Ready)),
    );
    let watcher = {
        let ops = ops.clone();
        tokio::spawn(async move {
            while !ops
                .calls()
                .contains(&Call::ApplyStart(cert_controller.clone()))
            {
                tokio::time::sleep(secs(1)).await;
            }
            certificate.open();
        })
    };
    let cfg = config(StallPolicy {
        warn_after: secs(30),
        abort_after: Some(secs(600)),
    });
    let result = run(
        &ops,
        plan_of(&manifests),
        &cfg,
        Arc::new(Recorder::default()),
    )
    .await;
    watcher.abort();
    let result = result.expect("the deploy finishes");
    assert_eq!(
        (result.failed, result.cancelled),
        (0, 0),
        "{:?}",
        result.failures
    );
}

/// A fresh deploy of a rendered build with network policy, cert-manager and
/// the monitoring module finishes, with each workload applied after the
/// policies that select its pods.
#[tokio::test(start_paused = true)]
async fn a_fresh_deploy_under_network_policy_finishes() {
    let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/operator-graphs/netpol-eks.json");
    let manifests: Vec<Value> =
        serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    let ops = Arc::new(ScriptedOps::new());
    let cfg = config(StallPolicy {
        warn_after: secs(30),
        abort_after: Some(secs(600)),
    });
    let result = run(
        &ops,
        plan_of(&manifests),
        &cfg,
        Arc::new(Recorder::default()),
    )
    .await
    .expect("the deploy finishes");
    assert_eq!(
        (result.failed, result.cancelled),
        (0, 0),
        "{:?}",
        result.failures
    );
    let calls = ops.calls();
    let applied = |rid: &ResourceId| {
        calls
            .iter()
            .position(|c| *c == Call::ApplyStart(rid.clone()))
            .unwrap()
    };
    let webhook = ResourceId::new("apps", "Deployment", "cert-manager", "cert-manager-webhook");
    let policy = ResourceId::new(
        "networking.k8s.io",
        "NetworkPolicy",
        "cert-manager",
        "cert-manager-webhook-apiserver-ingress",
    );
    assert!(applied(&policy) < applied(&webhook));
}

// Whether a change passes on to what depends on it.

/// Return whether the readiness wait of Deployment `name` was told that
/// this deploy changed something it depends on.
fn inputs_changed(ops: &ScriptedOps, name: &str) -> bool {
    !ops.changes_received(&rid("Deployment", name))
        .expect("a readiness wait")
        .changed
        .is_empty()
}

/// Return the objects the readiness wait of Deployment `name` was told
/// this deploy changed, as `Kind/name`.
fn changed_names(ops: &ScriptedOps, name: &str) -> Vec<String> {
    ops.changes_received(&rid("Deployment", name))
        .expect("a readiness wait")
        .changed
        .iter()
        .map(|r| format!("{}/{}", r.kind, r.name))
        .collect()
}

/// An unchanged object below changed ones knows that something it depends
/// on changed, so a crash it reported before the change does not fail it.
#[tokio::test(start_paused = true)]
async fn an_unchanged_node_below_two_changed_nodes_is_told_of_the_change() {
    let manifests = vec![
        m("Deployment", "grant", &[]),
        m("Deployment", "schema", &[]),
        m("Deployment", "db", &["grant", "schema"]),
        m("Deployment", "api", &["db"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    run(
        &ops,
        plan_with_skips(&manifests, &["db"]),
        &config(quiet_watchdog()),
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();
    assert!(!inputs_changed(&ops, "grant"));
    assert!(!inputs_changed(&ops, "schema"));
    assert!(inputs_changed(&ops, "db"));
    assert_eq!(
        changed_names(&ops, "db"),
        ["Deployment/grant", "Deployment/schema"]
    );
    assert_eq!(
        ops.changes_received(&rid("Deployment", "db"))
            .unwrap()
            .applied_at,
        None
    );
    assert!(inputs_changed(&ops, "api"));
}

/// An unchanged object that depends on nothing this deploy changed is
/// judged as before.
#[tokio::test(start_paused = true)]
async fn an_unchanged_node_with_no_change_above_it_is_not_told_of_one() {
    let manifests = vec![m("Deployment", "db", &[]), m("Deployment", "api", &["db"])];
    let ops = Arc::new(ScriptedOps::new());
    run(
        &ops,
        plan_with_skips(&manifests, &["db"]),
        &config(quiet_watchdog()),
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();
    assert_eq!(
        ops.changes_received(&rid("Deployment", "db")),
        Some(Default::default())
    );
    assert!(!inputs_changed(&ops, "api"));
}

/// A change passes through an unchanged node to the nodes below it.
#[tokio::test(start_paused = true)]
async fn a_change_passes_through_an_unchanged_middle_node() {
    let manifests = vec![
        m("Deployment", "grant", &[]),
        m("Deployment", "middle", &["grant"]),
        m("Deployment", "db", &["middle"]),
        m("Deployment", "api", &["db"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    run(
        &ops,
        plan_with_skips(&manifests, &["middle", "db"]),
        &config(quiet_watchdog()),
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();
    assert!(inputs_changed(&ops, "middle"));
    assert!(inputs_changed(&ops, "db"));
    assert!(inputs_changed(&ops, "api"));
    for node in ["middle", "db", "api"] {
        assert_eq!(changed_names(&ops, node), ["Deployment/grant"], "{node}");
    }
}

/// A node changed below a change passes on both, and the list is sorted by
/// kind and name whatever order the changes finished in.
#[tokio::test(start_paused = true)]
async fn changed_objects_add_up_and_are_sorted() {
    let manifests = vec![
        m("Job", "alpha", &[]),
        m("Service", "zeta", &[]),
        m("Deployment", "db", &["alpha", "zeta"]),
        m("Deployment", "api", &["db"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    run(
        &ops,
        plan_with_skips(&manifests, &[]),
        &config(quiet_watchdog()),
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();
    assert_eq!(changed_names(&ops, "db"), ["Job/alpha", "Service/zeta"]);
    assert_eq!(
        changed_names(&ops, "api"),
        ["Deployment/db", "Job/alpha", "Service/zeta"]
    );
}

/// An unchanged object that fails after this deploy changed something it
/// depends on names that change instead of blaming an earlier deploy.
#[tokio::test(start_paused = true)]
async fn an_unchanged_failure_names_the_change_it_depends_on() {
    let manifests = vec![
        m("Job", "grant", &[]),
        m("Deployment", "db", &["grant"]),
        m("Deployment", "api", &["db"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "db"),
        NodeScript::default().ready(Behaviour::Now(Ready::Failed(
            "CrashLoopBackOff: pod db-0/main: CrashLoopBackOff after 6 restarts".into(),
        ))),
    );
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["db"]),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!(result.failed, 1);
    let failed = failures(&rec);
    assert_eq!(failed.len(), 1);
    let (node, message) = &failed[0];
    assert_eq!(*node, NodeId::Resource(rid("Deployment", "db")));
    assert_eq!(
        message,
        "CrashLoopBackOff: pod db-0/main: CrashLoopBackOff after 6 restarts. This deploy did \
         not change Deployment db. It changed Job grant, which Deployment db depends on. Kix \
         did not deploy the object that depends on it. Fix Deployment/db@default or the \
         changed objects it depends on, then deploy again, or pass --on-error continue to \
         deploy the objects that do not depend on it."
    );
}

/// Build a `Policy` whose dependents wait only until it is applied. The kind
/// is made up: no kind is named in the engine.
fn policy(name: &str) -> Value {
    let mut v = m("Policy", name, &[]);
    v["metadata"]["annotations"][keys::READINESS] = json!(
        r#"{"condition":{"type":"Accepted","status":"True"},"dependentsWaitFor":"existence"}"#
    );
    v
}

/// A script whose readiness wait ends only once `rid` was applied, as the
/// controller of a policy judges it only once the object it targets exists.
fn judged_after(ops: &Arc<ScriptedOps>, rid: ResourceId, verdict: Ready) -> NodeScript {
    let gate = Gate::new();
    let (ops, opens) = (ops.clone(), gate.clone());
    tokio::spawn(async move {
        while !ops.calls().contains(&Call::ApplyEnd(rid.clone())) {
            tokio::time::sleep(secs(1)).await;
        }
        opens.open();
    });
    NodeScript::default().ready(Behaviour::Gate(gate, verdict))
}

/// The policy is applied first and judged last, and the deploy waits for it.
#[tokio::test(start_paused = true)]
async fn a_dependent_runs_once_a_policy_is_applied() {
    let gateway = rid("Deployment", "gateway");
    for skip in [&[][..], &["p"][..], &["gateway"][..]] {
        let manifests = vec![
            policy("p"),
            m("Deployment", "gateway", &["p"]),
            m("Deployment", "route", &["gateway"]),
        ];
        let ops = Arc::new(ScriptedOps::new());
        if !skip.contains(&"gateway") {
            let script = judged_after(&ops, gateway.clone(), Ready::Ready);
            ops.script(rid("Policy", "p"), script);
        }
        let result = run(
            &ops,
            plan_with_skips(&manifests, skip),
            &config(quiet_watchdog()),
            Arc::new(Recorder::default()),
        )
        .await
        .unwrap();
        assert_eq!((result.failed, result.cancelled), (0, 0), "{skip:?}");
        assert_eq!(result.unchanged, skip.len(), "{skip:?}");
        let calls = ops.calls();
        let policy = rid("Policy", "p");
        let at = |call: Call| first(&calls, |c| *c == call);
        // An unchanged gateway is on the cluster from the start.
        if !skip.contains(&"gateway") {
            assert!(at(Call::ReadyEnd(gateway.clone())) < at(Call::ReadyStart(policy.clone())));
        }
        assert!(
            at(Call::ReadyEnd(policy.clone()))
                < first(&calls, |c| matches!(c, Call::Finalize { .. })),
            "unchanged {skip:?}: {calls:?}"
        );
        if skip.is_empty() {
            assert!(at(Call::ApplyEnd(policy)) < at(Call::ApplyStart(gateway.clone())));
        }
    }
}

/// An update of the policy alone waits for the verdict on it.
#[tokio::test(start_paused = true)]
async fn an_update_of_a_policy_alone_waits_for_it() {
    let manifests = vec![policy("p"), m("Deployment", "gateway", &["p"])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Policy", "p"),
        NodeScript::default().ready(Behaviour::After(secs(40), Ready::Ready)),
    );
    let result = run(
        &ops,
        plan_with_skips(&manifests, &["gateway"]),
        &config(quiet_watchdog()),
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();
    assert_eq!((result.unchanged, result.failed), (1, 0));
    let finalized = ops.time_of(|c| matches!(c, Call::Finalize { .. }));
    assert!(finalized >= Some(secs(40)), "{finalized:?}");
}

/// A refused policy fails the deploy, and what depends on it stays deployed.
#[tokio::test(start_paused = true)]
async fn a_refused_policy_fails_the_deploy_after_its_dependent_exists() {
    let manifests = vec![policy("p"), m("Deployment", "gateway", &["p"])];
    let gateway = rid("Deployment", "gateway");
    let ops = Arc::new(ScriptedOps::new());
    let script = judged_after(&ops, gateway.clone(), Ready::Failed("refused".into()));
    ops.script(rid("Policy", "p"), script);
    let rec = Arc::new(Recorder::default());
    let result = run(
        &ops,
        plan_of(&manifests),
        &config(quiet_watchdog()),
        rec.clone(),
    )
    .await
    .unwrap();
    assert_eq!((result.failed, result.cancelled), (1, 0));
    assert_eq!(result.failed_after_apply, 1);
    assert!(ops.calls().contains(&Call::ApplyEnd(gateway)));
    assert_eq!(
        failures(&rec),
        [(NodeId::Resource(rid("Policy", "p")), "refused".to_string())]
    );
}

/// A policy that could not be applied does not exist, so nothing that
/// depends on it runs.
#[tokio::test(start_paused = true)]
async fn a_policy_that_is_not_applied_holds_back_its_dependents() {
    let manifests = vec![policy("p"), m("Deployment", "gateway", &["p"])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Policy", "p"),
        NodeScript::default().apply(Behaviour::Now(Err(ApplyFailure::Other("boom".into())))),
    );
    let result = run(
        &ops,
        plan_of(&manifests),
        &config(quiet_watchdog()),
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();
    assert_eq!((result.failed, result.cancelled), (1, 1));
    assert_eq!(result.failed_after_apply, 0);
    let gateway = rid("Deployment", "gateway");
    assert!(!ops.calls().contains(&Call::ApplyStart(gateway)));
}

/// A policy whose dependent was not deployed is reported as applied and not
/// checked, without a wait for a verdict that cannot come.
#[tokio::test(start_paused = true)]
async fn a_policy_without_its_dependent_is_not_waited_for() {
    let manifests = vec![
        policy("p"),
        m("Deployment", "slow", &[]),
        m("Deployment", "gateway", &["p", "slow"]),
    ];
    for on_error in [OnErrorPolicy::Stop, OnErrorPolicy::Continue] {
        for skip in [&[][..], &["p"][..]] {
            let ops = Arc::new(ScriptedOps::new());
            ops.script(
                rid("Policy", "p"),
                NodeScript::default().ready(Behaviour::Hang),
            );
            ops.script(
                rid("Deployment", "slow"),
                NodeScript::default().ready(Behaviour::After(secs(9), Ready::Failed("bad".into()))),
            );
            let mut cfg = config(quiet_watchdog());
            cfg.on_error = on_error;
            let rec = Arc::new(Recorder::default());
            let result = run(&ops, plan_with_skips(&manifests, skip), &cfg, rec.clone()).await;
            if let Ok(result) = result {
                // The gateway alone never ran.
                assert_eq!(result.cancelled, 1, "unchanged {skip:?}");
            }
            let failed = failures(&rec);
            let p = NodeId::Resource(rid("Policy", "p"));
            if skip.is_empty() {
                assert_eq!(failed.len(), 2, "{failed:?}");
                assert_eq!(failed[1], (p.clone(), NOT_CHECKED.to_string()));
            } else {
                assert_eq!(failed.len(), 1, "{failed:?}");
            }
            assert_eq!(rec.terminal_count(&p), 1);
            assert!(!ready_starts(&ops).contains(&rid("Policy", "p")));
        }
    }
}

/// A policy is judged only once all its dependents are on the cluster, and a
/// deploy that stops on another failure still waits for the verdict.
#[tokio::test(start_paused = true)]
async fn a_policy_is_checked_after_its_last_dependent_even_when_the_deploy_stops() {
    let manifests = vec![
        policy("p"),
        m("ConfigMap", "quick", &["p"]),
        m("Deployment", "gateway", &["p"]),
        m("Deployment", "bad", &[]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Policy", "p"),
        NodeScript::default().ready(Behaviour::Now(Ready::Failed("refused".into()))),
    );
    ops.script(
        rid("Deployment", "gateway"),
        NodeScript::default().ready(Behaviour::After(secs(60), Ready::Ready)),
    );
    ops.script(
        rid("Deployment", "bad"),
        NodeScript::default().ready(Behaviour::After(secs(9), Ready::Failed("bad".into()))),
    );
    let mut cfg = config(quiet_watchdog());
    cfg.on_error = OnErrorPolicy::Stop;
    let rec = Arc::new(Recorder::default());
    run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap_err();
    let policy = rid("Policy", "p");
    assert!(ops.time_of(|c| *c == Call::ReadyStart(policy.clone())) >= Some(secs(60)));
    assert_eq!(
        failures(&rec)[1],
        (NodeId::Resource(policy), "refused".to_string())
    );
}

/// A deploy that stops still checks a policy it changed when what depends on
/// it is unchanged, or is itself released early. The next deploy would find
/// both unchanged and not read the policy.
#[tokio::test(start_paused = true)]
async fn a_stopped_deploy_checks_a_policy_whose_dependent_exists() {
    let mut outer = policy("outer");
    outer["metadata"]["annotations"][keys::DEPENDS_ON] = json!("h_p");
    let unchanged_gateway = vec![
        policy("p"),
        m("Deployment", "gateway", &["p"]),
        m("Deployment", "bad", &[]),
    ];
    let chain = vec![
        policy("p"),
        outer,
        m("Deployment", "bad", &[]),
        m("Deployment", "gateway", &["outer", "bad"]),
    ];
    for (manifests, skip) in [(unchanged_gateway, &["gateway"][..]), (chain, &[][..])] {
        let ops = Arc::new(ScriptedOps::new());
        let p = rid("Policy", "p");
        ops.script(
            p.clone(),
            NodeScript::default().apply(Behaviour::After(secs(5), Ok(ApplyAction::Configured))),
        );
        ops.script(
            rid("Deployment", "bad"),
            NodeScript::default().apply(Behaviour::After(
                secs(if skip.is_empty() { 9 } else { 1 }),
                Err(ApplyFailure::Other("boom".into())),
            )),
        );
        let mut cfg = config(quiet_watchdog());
        cfg.on_error = OnErrorPolicy::Stop;
        let rec = Arc::new(Recorder::default());
        run(&ops, plan_with_skips(&manifests, skip), &cfg, rec.clone())
            .await
            .unwrap_err();
        assert!(ready_starts(&ops).contains(&p), "unchanged {skip:?}");
        assert!(
            failures(&rec)
                .iter()
                .all(|(n, _)| *n != NodeId::Resource(p.clone()))
        );
    }
}

/// A cancelled deploy gives a released policy one verdict.
#[tokio::test(start_paused = true)]
async fn a_cancelled_deploy_gives_a_released_policy_one_verdict() {
    let manifests = vec![policy("p"), m("Deployment", "gateway", &["p"])];
    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "gateway"),
        NodeScript::default().ready(Behaviour::Hang),
    );
    let cfg = config(quiet_watchdog());
    let cancel = cfg.cancel.clone();
    tokio::spawn(async move {
        tokio::time::sleep(secs(5)).await;
        cancel.cancel();
    });
    let rec = Arc::new(Recorder::default());
    let err = run(&ops, plan_of(&manifests), &cfg, rec.clone())
        .await
        .unwrap_err();
    assert!(matches!(err, DeployError::Cancelled { .. }), "{err}");
    assert_eq!(rec.terminal_count(&NodeId::Resource(rid("Policy", "p"))), 1);
}

/// The dependents wait for readiness when the key is absent, has another
/// value, or stands without a rule Kix can read.
#[test]
fn only_the_key_beside_a_rule_releases_dependents_early() {
    let releases = |rule: &str| {
        let mut v = m("Policy", "p", &[]);
        v["metadata"]["annotations"][keys::READINESS] = json!(rule);
        plan_of(&[v]).nodes[0].releases_dependents_early
    };
    let rule = r#""condition":{"type":"Accepted","status":"True"}"#;
    assert!(releases(&format!(
        r#"{{{rule},"dependentsWaitFor":"existence"}}"#
    )));
    assert!(!releases(&format!("{{{rule}}}")));
    assert!(!releases(&format!(
        r#"{{{rule},"dependentsWaitFor":"readiness"}}"#
    )));
    assert!(!releases(r#"{"dependentsWaitFor":"existence"}"#));
}

/// The order of the plan is the usual one: a deploy of the dependent alone
/// takes the policy along.
#[test]
fn a_plan_of_a_dependent_holds_its_policy() {
    let manifests = vec![
        policy("p"),
        m("Deployment", "gateway", &["p"]),
        m("ConfigMap", "other", &[]),
    ];
    let mut plan = plan_of(&manifests);
    assert_eq!(plan.edges.len(), 1);
    let gateway = NodeId::Resource(rid("Deployment", "gateway"));
    let left = plan.retain_closure(&HashSet::from([gateway]), |_| &[]);
    let left: Vec<&NodeId> = left.iter().map(|n| &n.id).collect();
    assert_eq!(left, [&NodeId::Resource(rid("ConfigMap", "other"))]);
}

/// Return a plan as [`plan_with_skips`] does, for a run that checks the
/// whole build.
fn checking_plan(manifests: &[Value], skip: &[&str]) -> DeployPlan {
    let mut plan = plan_with_skips(manifests, skip);
    plan.checks_build = true;
    plan
}

/// Return ops under which the named Deployments never become ready.
fn ops_with_unready(names: &[&str]) -> Arc<ScriptedOps> {
    let ops = Arc::new(ScriptedOps::new());
    for name in names {
        ops.script(
            rid("Deployment", name),
            NodeScript::default().ready(Behaviour::Now(Ready::Failed("CrashLoopBackOff".into()))),
        );
    }
    ops
}

fn finalized(ops: &ScriptedOps) -> bool {
    ops.calls()
        .iter()
        .any(|c| matches!(c, Call::Finalize { .. }))
}

fn aborted(ops: &ScriptedOps) -> bool {
    ops.calls().iter().any(|c| matches!(c, Call::Abort { .. }))
}

fn deletes(ops: &ScriptedOps) -> bool {
    ops.calls().iter().any(|c| matches!(c, Call::Delete(_)))
}

/// The build renamed Deployment `old` to `new`, and `new` never starts. An
/// earlier deploy wrote everything and failed, so this one has nothing to
/// write. It fails too and keeps the working `old`, under either error
/// policy, whether or not the record is among the objects it writes.
#[tokio::test(start_paused = true)]
async fn a_repeated_deploy_keeps_the_orphans_while_a_build_object_is_not_ready() {
    let manifests = vec![
        m("Deployment", "new", &[]),
        m("Activation", "build", &["new"]),
    ];
    for on_error in [OnErrorPolicy::Stop, OnErrorPolicy::Continue] {
        for skip in [&["new", "build"][..], &["new"][..]] {
            let ops = ops_with_unready(&["new"]);
            let mut cfg = config(quiet_watchdog());
            cfg.on_error = on_error;
            let result = run_with_orphans(
                &ops,
                checking_plan(&manifests, skip),
                &[rid("Deployment", "old")],
                &[m("Deployment", "old", &[])],
                PrunePolicy::Delete,
                &cfg,
                Arc::new(Recorder::default()),
            )
            .await;
            let counts = match &result {
                Ok(r) => r,
                Err(e) => e.partial(),
            };
            assert_eq!(counts.failed, 1, "{on_error:?} {skip:?} {result:?}");
            assert_eq!(ready_starts(&ops), [rid("Deployment", "new")]);
            assert!(!deletes(&ops), "{on_error:?} {skip:?} {:?}", ops.calls());
            assert!(!finalized(&ops), "{on_error:?} {skip:?}");
            assert!(aborted(&ops), "{on_error:?} {skip:?}");
        }
    }
}

/// An unchanged object that nothing in the run depends on is checked after
/// the last write, so it cannot stop a rollback halfway. Every such object
/// is checked, so the run names all that are not ready.
#[tokio::test(start_paused = true)]
async fn the_rest_of_the_build_is_checked_after_the_last_write() {
    let manifests = vec![
        m("Deployment", "a-bad", &[]),
        m("Deployment", "b-bad", &[]),
        m("Deployment", "c-good", &[]),
        m("ConfigMap", "first", &[]),
        m("ConfigMap", "second", &["first"]),
        m(
            "Activation",
            "build",
            &["a-bad", "b-bad", "c-good", "second"],
        ),
    ];
    for on_error in [OnErrorPolicy::Stop, OnErrorPolicy::Continue] {
        let ops = ops_with_unready(&["a-bad", "b-bad"]);
        let mut cfg = config(quiet_watchdog());
        cfg.on_error = on_error;
        cfg.concurrency = 1;
        let rec = Arc::new(Recorder::default());
        let plan = checking_plan(&manifests, &["a-bad", "b-bad", "c-good", "build"]);
        let total_nodes = plan.nodes().len();
        let error = run(&ops, plan, &cfg, rec.clone()).await.unwrap_err();
        let counts = error.partial();
        assert_eq!(
            (counts.created, counts.unchanged, counts.failed),
            (2, 2, 2),
            "{counts:?}"
        );
        assert_eq!(counts.failed_last_checks, 2, "{counts:?}");
        assert_eq!(total(counts), total_nodes, "{counts:?}");
        let calls = ops.calls();
        let last_write = calls
            .iter()
            .rposition(|c| matches!(c, Call::ApplyEnd(_)))
            .unwrap();
        let first_check = first(
            &calls,
            |c| matches!(c, Call::ReadyStart(rid) if rid.kind == "Deployment"),
        );
        assert!(last_write < first_check, "{calls:?}");
        let failed = failed_messages(&rec);
        assert_eq!(failed.len(), 2, "{failed:?}");
        for message in failed {
            assert!(message.contains("did not change it"), "{message}");
            assert!(!message.contains("--on-error"), "{message}");
        }
    }
}

/// Once every object is ready, the same run deletes what left the build and
/// finalizes, in that order.
#[tokio::test(start_paused = true)]
async fn a_run_deletes_the_orphans_after_every_check_passed() {
    let manifests = vec![
        m("Deployment", "new", &[]),
        m("Activation", "build", &["new"]),
    ];
    let ops = Arc::new(ScriptedOps::new());
    let result = run_with_orphans(
        &ops,
        checking_plan(&manifests, &["new", "build"]),
        &[rid("Deployment", "old")],
        &[m("Deployment", "old", &[])],
        PrunePolicy::Delete,
        &config(quiet_watchdog()),
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap();
    assert_eq!((result.unchanged, result.failed, result.pruned), (2, 0, 1));
    let calls = ops.calls();
    let checked = first(&calls, |c| *c == Call::ReadyEnd(rid("Deployment", "new")));
    let deleted = first(&calls, |c| *c == Call::Delete(rid("Deployment", "old")));
    let ended = first(&calls, |c| matches!(c, Call::Finalize { .. }));
    assert!(checked < deleted && deleted < ended, "{calls:?}");
}

/// Under `--on-error continue`, a run in which an object failed still makes
/// its record current, but it deletes nothing. A drift repair, which checks
/// nothing it left unchanged, deletes as before.
#[tokio::test(start_paused = true)]
async fn a_run_with_a_failure_deletes_nothing_unless_it_is_a_repair() {
    let manifests = vec![m("Deployment", "new", &[]), m("ConfigMap", "cm", &[])];
    for check_unchanged in [true, false] {
        let ops = ops_with_unready(&["new"]);
        let mut cfg = config(quiet_watchdog());
        cfg.check_unchanged = check_unchanged;
        let mut plan = plan_of(&manifests);
        plan.checks_build = check_unchanged;
        let result = run_with_orphans(
            &ops,
            plan,
            &[rid("Deployment", "old")],
            &[m("Deployment", "old", &[])],
            PrunePolicy::Delete,
            &cfg,
            Arc::new(Recorder::default()),
        )
        .await
        .unwrap();
        assert_eq!((result.failed, result.failed_last_checks), (1, 0));
        assert_eq!(deletes(&ops), !check_unchanged, "{:?}", ops.calls());
        assert!(finalized(&ops));
    }
}

/// A run that stops on a failed write starts none of the last checks and
/// counts their objects as unchanged. One cancelled during the last checks
/// neither deletes nor finalizes.
#[tokio::test(start_paused = true)]
async fn a_run_that_stops_early_leaves_the_last_checks_out() {
    let manifests = vec![m("Deployment", "bad", &[]), m("Deployment", "idle", &[])];
    let ops = ops_with_unready(&["bad"]);
    let mut cfg = config(quiet_watchdog());
    cfg.on_error = OnErrorPolicy::Stop;
    let error = run(
        &ops,
        checking_plan(&manifests, &["idle"]),
        &cfg,
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap_err();
    let counts = error.partial();
    assert_eq!(
        (counts.failed, counts.unchanged, counts.cancelled),
        (1, 1, 0)
    );
    assert_eq!(ready_starts(&ops), [rid("Deployment", "bad")]);

    let ops = Arc::new(ScriptedOps::new());
    ops.script(
        rid("Deployment", "idle"),
        NodeScript::default().ready(Behaviour::Hang),
    );
    let cfg = config(quiet_watchdog());
    let cancel = cfg.cancel.clone();
    tokio::spawn(async move {
        tokio::time::sleep(secs(5)).await;
        cancel.cancel();
    });
    let error = run(
        &ops,
        checking_plan(&manifests, &["idle"]),
        &cfg,
        Arc::new(Recorder::default()),
    )
    .await
    .unwrap_err();
    assert!(matches!(error, DeployError::Cancelled { .. }), "{error:?}");
    assert_eq!(total(error.partial()), 2);
    assert!(aborted(&ops) && !finalized(&ops), "{:?}", ops.calls());
}
