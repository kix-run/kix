//! DAG-streaming deploy scheduler.
//!
//! Every node in the [`DeployPlan`] becomes ready to execute when its direct predecessors
//! have emitted [`Verdict::Ready`]. Independent subtrees stream through in
//! parallel, bounded by [`SchedulerConfig::concurrency`].
//!
//! # The engine task never awaits external I/O while nodes are in flight
//!
//! Every unit of work (a node, a discovery refresh, or a checkpoint) runs as a task
//! spawned into one `JoinSet`, so the runtime continues polling it while the
//! supervisor runs. The supervisor awaits only its `JoinSet`,
//! the cancel token, and the watchdog. Work that may block another task must
//! remain spawned because an unpolled future makes no progress and fires no
//! deadline.
//!
//! All cluster interactions go through [`Cluster`], which provides resource I/O,
//! deployment record persistence, and secret hydration. Tests supply
//! `ops::scripted::ScriptedOps` to run the scheduler without a live cluster.
//! [`Cluster`] also determines whether a run is a dry run.
//!
//! `run_deploy` is private to the library and accepts only plans constructed
//! by library entry points.
//!
//! The planner produces `Apply`, `Skip`, and `Replace` transitions.

#[cfg(test)]
mod engine_tests;
mod node;
mod plan;
#[cfg(test)]
mod tests;

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::Arc;
use std::time::Duration;

use thiserror::Error;
use tokio::task::JoinSet;

use crate::manifest::types::ResourceId;
#[cfg(test)]
use crate::manifest::{keys, lifecycle, types::CLUSTER_SCOPED};

use super::apply::ApplyAction;
use super::cancel::CancelToken;
use super::edges::Prior;
use super::graph::Walked;
use super::ops::{Cluster, DeployRecord, Left, RecordWriteError, ResourceIo};
use super::prune_guard::Pruned;
use super::readiness::{self, DeletePath, Deletion, Runner};
use super::stream::{
    CancelReason, DeployEvent, DeployObserver, DeployResult, NodeDetail, NodeFailure, NodeId,
    Phase, TransitionKind, Verdict,
};
use super::watchdog::{self, Progress, StallPolicy};
#[cfg(test)]
use super::{apply::ChangeAction, graph::ResourceGraph};

pub(crate) use node::prune_order;
#[cfg(test)]
use node::recreate_refusal;
use node::{Applied, NodeCtx, NodeOutcome, execute_node, wait_released, with_sentence};
use plan::{SchedulerState, is_crd_like, runs_task};

pub use plan::{DeployPlan, LastRuns, PlanNodeEntry};

/// Policy for handling a node that reaches `Verdict::Failed`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OnErrorPolicy {
    /// Halt the deploy immediately.
    Stop,
    /// Continue sibling subtrees and cancel transitive dependents of the failed
    /// node.
    Continue,
}

/// Policy for handling orphaned resources after all plan nodes terminate.
///
/// The plan document maps it to its own type for `flags.prune`, so this
/// type does not set the JSON of a plan or a saved plan file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PrunePolicy {
    /// Do not look for orphans at all (`--skip-orphan-check`).
    Skip,
    /// Report orphans and keep them, recorded on the new Activation for a
    /// later `--prune` or `kix gc` (the default).
    WarnOnly,
    /// Delete orphans in reverse-topological order (`--prune`).
    Delete,
}

/// How a run whose nodes all reached a verdict ends.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ending {
    /// Stamp the unchanged objects with the run's record, handle the orphans
    /// with this policy, and make the record current.
    Finalize(PrunePolicy),
    /// Delete the orphans before any node runs (`--prune-first`), then
    /// stamp the unchanged objects and make the record current. A removed
    /// object then stops before anything that replaces it starts, which
    /// frees room on a full cluster.
    PruneFirst,
    /// The plan holds only the part of the build that `kix deploy --only`
    /// selected. Mark the record `Partial` and leave the previous record
    /// current. Nothing is stamped, pruned, or superseded.
    Partial,
}

/// Default for [`SchedulerConfig::concurrency`]: maximum nodes in flight.
/// Bounds concurrent requests to keep the HTTP connection pool and the API
/// server's rate limiter within safe limits on wide clusters.
pub const CONCURRENCY: usize = 64;

/// Checkpoint every N terminal verdicts to the Activation CR. Keeps write
/// pressure modest on the API server while recording crash-recovery progress
/// every few seconds.
const CHECKPOINT_BATCH: usize = 16;

/// The failure of an applied object whose dependents were not all deployed
/// ([`PlanNodeEntry::releases_dependents_early`]).
const NOT_CHECKED: &str = "Kix applied it, but did not check whether it is ready, because an \
     object that depends on it was not deployed. Fix the other failures, then deploy again.";

/// Timeout for best-effort cluster calls awaited inline after the node phase,
/// such as the final checkpoint, finalization, and the reads that describe a
/// prune.
pub(crate) const INLINE_BEST_EFFORT_TIMEOUT: Duration = Duration::from_secs(60);

/// Write the applied hashes of the objects the run applied to the revisions
/// that name them, and tell `observer` if the write fails. A later call
/// writes only what the run applied since, and what a failed call left.
async fn write_applied(record: &dyn DeployRecord, observer: &dyn DeployObserver) {
    let failed =
        match tokio::time::timeout(INLINE_BEST_EFFORT_TIMEOUT, record.write_applied()).await {
            Ok(Ok(())) => return,
            Ok(Err(e)) => e.to_string(),
            Err(_) => format!("no answer within {}s", INLINE_BEST_EFFORT_TIMEOUT.as_secs()),
        };
    observer.on_event(&DeployEvent::BestEffortFailed {
        what: "applied hashes".into(),
        message: failed,
    });
}

pub struct SchedulerConfig {
    pub timeout: Duration,
    pub on_error: OnErrorPolicy,
    pub cancel: CancelToken,
    /// Maximum nodes in flight. See [`CONCURRENCY`].
    pub concurrency: usize,
    /// Thresholds for progress watchdog warnings and aborts.
    pub stall: StallPolicy,
    /// Read the live object of every unchanged node that a node with work
    /// depends on before its dependents run, and fail the deploy on it when
    /// it is not ready. `kix deploy` and the operator's deploy of a new build
    /// enable this. The operator disables it while it repairs drift on a
    /// running build, because that runs every requeue and an unchanged object
    /// that never reports ready would fail the record every cycle.
    pub check_unchanged: bool,
    /// Whether failure messages may name `kix deploy` flags as the next step.
    /// The CLI sets it; the operator has no flags to pass.
    pub names_flags: bool,
}

/// What a run that failed to begin knows about its deployment record.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RecordStart {
    /// The record was not started: an earlier step failed, or the API
    /// server refused the start.
    NotStarted,
    /// The start did not answer in time or failed without a refusal, so the
    /// record may have been started.
    Unknown,
}

#[derive(Error, Debug)]
pub enum DeployError {
    /// The Activation record could not be started, so nothing was applied.
    #[error(
        "could not read or start deployment records before applying\n  \
         Nothing was applied to the cluster.\n\n  \
         Cause:\n    {message}\n\n  \
         Next:\n    Resolve the problem above and run the deploy again."
    )]
    BeginFailed {
        message: String,
        partial: DeployResult,
        record: RecordStart,
    },

    #[error("deployment stopped: {count} resource operations failed")]
    NodesFailed { count: usize, partial: DeployResult },

    /// API discovery could not be refreshed after a CRD was applied. The run
    /// stopped rather than continuing with a stale view of available resource kinds.
    #[error("could not discover the resource types supported by the Kubernetes API: {message}")]
    DiscoveryFailed {
        message: String,
        partial: DeployResult,
    },

    #[error("deploy cancelled: {reason}")]
    Cancelled {
        reason: String,
        partial: DeployResult,
    },

    /// A spawned task panicked or was aborted unexpectedly.
    #[error("deployment could not continue: {message}")]
    Internal {
        message: String,
        partial: DeployResult,
    },

    /// Every node reached a verdict, but the Activation record could not be
    /// finalized. The record remains in `Deploying` and the previous
    /// activation stays current.
    #[error(
        "every object reached a result, but Kix could not mark this run's deployment record finished\n  \
         Cause:\n    {message}\n\n  \
         Cluster state:\n    \
         - This run's deployment record may still be in phase Deploying, and the previous deployment record remains Active.\n    \
         - The next `kix plan`, `kix deploy`, or `kix rollback` will warn about the Deploying record and show the `kubectl patch` command to clear it."
    )]
    FinalizeFailed {
        message: String,
        partial: DeployResult,
    },

    /// Every node reached a verdict, but the hashes of what the run applied
    /// could not be written to its revisions, so the run stopped before it
    /// finalized.
    #[error(
        "every object reached a result, but Kix could not record the applied hashes\n  \
         Cause:\n    {message}\n\n  \
         Cluster state:\n    \
         - Resource changes were applied to the cluster.\n    \
         - This deployment record was not finalized, so the previous deployment record remains current.\n\n  \
         Next:\n    \
         Run the deploy again to record the applied hashes and finalize the deployment record."
    )]
    AppliedNotRecorded {
        message: String,
        partial: DeployResult,
    },
}

impl DeployError {
    /// Return the counts accumulated before the run stopped.
    pub fn partial(&self) -> &DeployResult {
        match self {
            DeployError::BeginFailed { partial, .. }
            | DeployError::NodesFailed { partial, .. }
            | DeployError::DiscoveryFailed { partial, .. }
            | DeployError::Cancelled { partial, .. }
            | DeployError::Internal { partial, .. }
            | DeployError::FinalizeFailed { partial, .. }
            | DeployError::AppliedNotRecorded { partial, .. } => partial,
        }
    }
}

/// Identifies a `JoinSet` task so aborted or panicked tasks can be accounted
/// for by kind.
enum TaskKind {
    Node(NodeId),
    Rediscovery,
    Checkpoint,
}

/// Synthetic node identifier used by the watchdog while waiting for an API
/// discovery refresh after a CRD barrier.
static DISCOVERY_NODE: std::sync::LazyLock<NodeId> =
    std::sync::LazyLock::new(|| NodeId::Synthetic("api-discovery".into()));

/// Result reported back to the supervisor by a spawned task.
enum Done {
    Node(NodeId, NodeOutcome),
    Rediscovery(Result<(), String>),
    Checkpoint(Result<(), RecordWriteError>),
}

/// Execute a DAG-streaming deploy.
///
/// The scheduler maintains a ready queue. A node becomes ready as soon as all
/// of its predecessors emit `Verdict::Ready`. Concurrency is bounded by
/// [`SchedulerConfig::concurrency`]. On a node failure, the error policy
/// either halts the entire deploy ([`OnErrorPolicy::Stop`]) or cancels only
/// transitive dependents while sibling subtrees continue
/// ([`OnErrorPolicy::Continue`]).
///
/// Dependents of a CRD wait at a barrier until one API discovery refresh
/// completes after the CRD becomes ready. Multiple CRDs finishing concurrently
/// share a single refresh. A failed refresh stops the deploy.
///
/// After every plan node reaches a terminal verdict, orphans are pruned in
/// reverse-topological order of the old graph and the Activation CR is
/// finalized. Under [`Ending::Partial`] the run instead marks the record
/// `Partial` ([`super::ops::DeployRecord::end_partial`]).
///
/// A dry run ([`Cluster::dry_run`]) sends every write with `dryRun=All`,
/// writes no deployment record, and emits the same event stream for rendering.
/// Because dry runs persist nothing, readiness checks short-circuit to
/// `Ready` and dependents of failed nodes are still tried so all validation
/// errors surface in a single preview.
pub(crate) async fn run_deploy(
    cluster: Cluster,
    plan: DeployPlan,
    orphan_rids: &[ResourceId],
    prior: &Prior,
    ending: Ending,
    config: &SchedulerConfig,
    observer: Arc<dyn DeployObserver>,
) -> Result<DeployResult, DeployError> {
    let prune = match ending {
        Ending::Finalize(prune) => prune,
        Ending::PruneFirst => PrunePolicy::Delete,
        Ending::Partial => PrunePolicy::Skip,
    };
    let mut run = Run::new(&cluster, &plan, orphan_rids, prior, prune, config, observer);

    // Run the watchdog on its own task and timer so it fires even if the
    // scheduler loop stalls. It reports through the observer and cancels the
    // run via the cancel token without touching the cluster.
    let _watchdog = AbortOnDrop(tokio::spawn(watchdog::run(
        config.stall,
        run.progress.clone(),
        config.cancel.clone(),
        run.observer.clone(),
    )));

    // Publish the plan skeleton so renderers can draw the tree before any
    // node executes.
    run.emit(DeployEvent::PlanComputed {
        nodes: plan.to_plan_nodes(),
        edges: plan.edges.clone(),
    });

    run.begin().await?;
    let pruned_first = if ending == Ending::PruneFirst {
        let left = run.prune().await;
        run.stop_if_cancelled().await?;
        Some(left)
    } else {
        None
    };
    run.run_nodes().await?;
    run.close_out().await?;
    run.record_applied().await?;
    if run.stop_partial_closure().await {
        return Ok(run.result);
    }
    if ending == Ending::Partial {
        return run.end_partial().await;
    }
    run.migrate_unchanged().await;
    // An object that failed may be the replacement of one that left the
    // build, so a deploy with a failure deletes nothing. A repair, which
    // checks nothing it left unchanged, still prunes.
    let deletes = run.prune == PrunePolicy::Delete && config.check_unchanged && !run.dry_run;
    if deletes && run.result.failed > 0 {
        run.prune = PrunePolicy::WarnOnly;
    }
    let left = match pruned_first {
        Some(left) => left,
        None => {
            let left = run.prune().await;
            run.stop_if_cancelled().await?;
            left
        }
    };
    run.finalize(left).await
}

/// State for a single execution of [`run_deploy`].
struct Run<'a> {
    config: &'a SchedulerConfig,
    /// Orphaned resource IDs, and the objects earlier deploys made, which
    /// order the prune and fill the kept-orphans revision.
    orphan_rids: &'a [ResourceId],
    prior: &'a Prior,
    prune: PrunePolicy,
    progress: Arc<Progress>,
    observer: Arc<dyn DeployObserver>,
    dry_run: bool,
    resources: Arc<dyn ResourceIo>,
    record: Option<Arc<dyn DeployRecord>>,
    ctx: Arc<NodeCtx>,
    result: DeployResult,

    state: SchedulerState,
    tasks: JoinSet<Done>,
    // Maps Tokio task IDs to their role so aborted or panicked tasks can be
    // handled appropriately.
    kinds: HashMap<tokio::task::Id, TaskKind>,
    nodes_in_flight: usize,
    barrier: CrdBarrier,
    checkpoints: Checkpoints,
    // Set when the cancel token fires. All tasks are aborted and drained before
    // returning `DeployError::Cancelled`.
    cancelling: bool,
    /// Set when the deploy is stopping due to `OnErrorPolicy::Stop`, a failed
    /// discovery refresh, or cancellation.
    halting: bool,
    halting_reason: Option<String>,
    discovery_failed: Option<String>,
    /// Nodes that released their dependents and whose readiness is still to be
    /// checked, with what their apply returned.
    released: Vec<(NodeId, Option<Box<Applied>>)>,
    // Unchanged resources get the migration write the plan lists for them in
    // a batch after all nodes terminate (see `Run::migrate_unchanged`).
    skipped: Vec<ResourceId>,
    /// Whether the run checks the whole build ([`DeployPlan::checks_build`]).
    checks_build: bool,
    /// The unchanged nodes left for the checks after the last write.
    unchecked: Vec<NodeId>,
    /// The checks after the last write that are still to start.
    last_checks: VecDeque<NodeId>,
    /// The plan's judgement of which orphans' deletes delete data
    /// ([`DeployPlan::prune_deletes_data`]).
    prune_deletes_data: Option<HashSet<ResourceId>>,
}

impl<'a> Run<'a> {
    fn new(
        cluster: &Cluster,
        plan: &DeployPlan,
        orphan_rids: &'a [ResourceId],
        prior: &'a Prior,
        prune: PrunePolicy,
        config: &'a SchedulerConfig,
        observer: Arc<dyn DeployObserver>,
    ) -> Self {
        let progress = Arc::new(Progress::new());
        progress.set_readiness_budget(config.timeout);
        let released: HashSet<&NodeId> = plan
            .nodes
            .iter()
            .filter(|e| e.releases_dependents_early)
            .map(|e| &e.id)
            .collect();
        let mut waits = plan.edges.clone();
        waits.retain(|(_, predecessor)| !released.contains(predecessor));
        progress.set_plan(
            &waits,
            plan.nodes
                .iter()
                .filter(|e| e.kind != TransitionKind::Skip || e.rerun.is_some())
                .map(|e| e.id.clone()),
        );
        let dry_run = cluster.is_dry_run();
        let resources = cluster.resources().clone();
        let ctx = Arc::new(NodeCtx {
            resources: resources.clone(),
            record: cluster.record().cloned(),
            secrets: cluster.secrets().clone(),
            cancel: config.cancel.clone(),
            timeout: config.timeout,
            controllers: plan.controllers.clone(),
            dry_run,
            progress: progress.clone(),
            observer: observer.clone(),
            runner: if config.names_flags {
                Runner::Cli
            } else {
                Runner::Operator
            },
        });
        Self {
            config,
            orphan_rids,
            prior,
            prune,
            progress,
            observer,
            dry_run,
            resources,
            record: cluster.record().cloned(),
            ctx,
            result: DeployResult::default(),
            state: SchedulerState::new(plan, config.check_unchanged),
            tasks: JoinSet::new(),
            kinds: HashMap::new(),
            nodes_in_flight: 0,
            barrier: CrdBarrier::default(),
            checkpoints: Checkpoints::default(),
            cancelling: false,
            halting: false,
            halting_reason: None,
            discovery_failed: None,
            released: Vec::new(),
            skipped: Vec::new(),
            checks_build: plan.checks_build && config.check_unchanged && !dry_run,
            unchecked: Vec::new(),
            last_checks: VecDeque::new(),
            prune_deletes_data: plan.prune_deletes_data.clone(),
        }
    }

    fn emit(&self, event: DeployEvent) {
        self.progress.touch();
        if let DeployEvent::NodeStateChanged { node, verdict, .. } = &event
            && verdict.is_terminal()
        {
            self.progress.finished(node);
        }
        self.observer.on_event(&event);
    }

    /// Take the accumulated counts for an error return.
    fn partial(&mut self) -> DeployResult {
        std::mem::take(&mut self.result)
    }

    /// Begin the Activation record, stopping the run before any resource is
    /// applied if the record and its revisions cannot be written in time.
    async fn begin(&mut self) -> Result<(), DeployError> {
        // No nodes are in flight yet, so awaiting inline cannot block node tasks.
        let Some(record) = &self.record else {
            return Ok(());
        };
        let (message, start) =
            match tokio::time::timeout(INLINE_BEST_EFFORT_TIMEOUT, record.begin()).await {
                Ok(Ok(())) => return Ok(()),
                Ok(Err(e)) if e.may_have_started() => (e.to_string(), RecordStart::Unknown),
                Ok(Err(e)) => (e.to_string(), RecordStart::NotStarted),
                Err(_) => (
                    format!(
                        "updating the deployment record timed out after {}s",
                        INLINE_BEST_EFFORT_TIMEOUT.as_secs()
                    ),
                    RecordStart::Unknown,
                ),
            };
        self.emit(DeployEvent::Stopped {
            reason: message.clone(),
        });
        Err(DeployError::BeginFailed {
            message,
            partial: self.partial(),
            record: start,
        })
    }

    /// Execute plan nodes up to `concurrency` at a time until no nodes are
    /// running or ready.
    async fn run_nodes(&mut self) -> Result<(), DeployError> {
        self.state.seed_ready();
        let config = self.config;
        loop {
            self.admit_ready();

            // Exit when no nodes or discovery refreshes are running, no
            // further nodes can be admitted, and the checks after the last
            // write are done. Any in-flight checkpoint is
            // best-effort and will be aborted by `shutdown` below before
            // `close_out` writes the final totals.
            if self.nodes_in_flight == 0
                && !self.barrier.in_flight
                && (self.halting || self.state.ready_is_empty())
            {
                if self.start_last_checks() {
                    continue;
                }
                break;
            }

            let joined = if self.cancelling {
                self.tasks.join_next_with_id().await
            } else {
                tokio::select! {
                    biased;
                    _ = config.cancel.cancelled() => {
                        // Stop admitting new nodes, abort running tasks, and
                        // drain the JoinSet so completed and aborted tasks are
                        // both accounted for.
                        self.cancelling = true;
                        self.halting = true;
                        self.halting_reason = Some(cancel_reason(config));
                        self.tasks.abort_all();
                        continue;
                    }
                    joined = self.tasks.join_next_with_id() => joined,
                }
            };

            match joined {
                None => break,
                Some(Ok((task_id, done))) => {
                    self.kinds.remove(&task_id);
                    self.on_done(done);
                }
                Some(Err(join_err)) => self.on_join_error(join_err).await?,
            }
        }

        self.tasks.shutdown().await;
        Ok(())
    }

    /// Admit ready nodes up to the concurrency limit.
    fn admit_ready(&mut self) {
        let concurrency = self.config.concurrency.max(1);
        while !self.cancelling && self.nodes_in_flight < concurrency {
            if self.watch_released() {
                continue;
            }
            if let Some(node_id) = self.last_checks.pop_front() {
                self.spawn_node(node_id, true);
                continue;
            }
            if self.halting {
                break;
            }
            let Some(node_id) = self.state.pop_ready() else {
                break;
            };
            let entry = self.state.node_entry(&node_id).clone();
            let checked = self.state.is_checked(&node_id);

            // Nothing this run writes depends on the object, so its check
            // can wait until everything is written. An unrelated object that
            // is not ready then cannot stop a rollback halfway.
            if self.checks_build && entry.kind == TransitionKind::Skip && !checked {
                self.state.pass_on_changes(&node_id, false);
                self.state.mark_on_cluster(&node_id);
                self.state.release_dependents(&node_id);
                self.unchecked.push(node_id);
                continue;
            }

            // Complete a Skip node without a task unless its task reads the
            // live object. A skipped Job always does, to report a failed run
            // or recreate it under `kix.run/rerun`, and it also waits for a
            // run still in progress when something depends on it. Any other
            // Skip node reads it only when something in this deploy depends
            // on it (`SchedulerState::is_checked`), so the dependents run
            // only after the live object is checked.
            if matches!(entry.kind, TransitionKind::Skip)
                && !plan::skip_reads_live(&entry)
                && !checked
            {
                self.emit(DeployEvent::NodeStateChanged {
                    node: node_id.clone(),
                    kind: entry.kind,
                    verdict: Verdict::Running,
                    detail: None,
                });
                self.unchanged(&node_id, &entry);
                self.checkpoints.terminal();
                continue;
            }

            if entry.kind == TransitionKind::Skip
                && entry.releases_dependents_early
                && !self.dry_run
            {
                self.emit(DeployEvent::NodeStateChanged {
                    node: node_id.clone(),
                    kind: entry.kind,
                    verdict: Verdict::Running,
                    detail: None,
                });
                self.release(node_id, None);
                continue;
            }
            self.spawn_node(node_id, checked);
        }
    }

    /// Start the task of a node. `checked` is as for [`execute_node`].
    fn spawn_node(&mut self, node_id: NodeId, checked: bool) {
        let entry = self.state.node_entry(&node_id).clone();
        self.emit(DeployEvent::NodeStateChanged {
            node: node_id.clone(),
            kind: entry.kind,
            verdict: Verdict::Running,
            detail: None,
        });
        let ctx = self.ctx.clone();
        let id = node_id.clone();
        let inputs_changed = self.state.inputs_changed(&node_id);
        self.nodes_in_flight += 1;
        let handle = self.tasks.spawn(async move {
            let out = execute_node(&ctx, &entry, checked, &inputs_changed).await;
            Done::Node(id, out)
        });
        self.kinds.insert(handle.id(), TaskKind::Node(node_id));
    }

    /// Queue the checks of the unchanged objects nothing this run wrote
    /// depends on, once every write is done, and return whether checks are
    /// left to run. All of them run even when one fails, so the run names
    /// every object that is not ready. A run that stopped earlier starts none.
    fn start_last_checks(&mut self) -> bool {
        if !self.halting {
            self.last_checks = std::mem::take(&mut self.unchecked).into();
        }
        !self.cancelling && !self.last_checks.is_empty()
    }

    /// Finish an unchanged node without a check of its live object.
    fn unchanged(&mut self, node_id: &NodeId, entry: &PlanNodeEntry) {
        self.emit(DeployEvent::NodeStateChanged {
            node: node_id.clone(),
            kind: entry.kind,
            verdict: Verdict::Ready,
            detail: Some(NodeDetail::Applied(ApplyAction::Unchanged)),
        });
        self.result.unchanged += 1;
        self.push_skipped(node_id, entry);
        self.state.pass_on_changes(node_id, false);
        self.state.mark_terminal(node_id, true);
    }

    /// Let the dependents of a node run now that its object exists, and keep
    /// the node for [`Run::watch_released`].
    fn release(&mut self, node_id: NodeId, applied: Option<Box<Applied>>) {
        let changed = applied.as_ref().is_some_and(|a| a.changed());
        self.state.pass_on_changes(&node_id, changed);
        self.state.mark_on_cluster(&node_id);
        self.state.release_dependents(&node_id);
        self.released.push((node_id, applied));
    }

    /// Start the wait for one released node whose dependents are all on the
    /// cluster. The controller may judge the object only then, and the time
    /// the dependents take does not count against the node's limit. A run that
    /// stops on a failure still starts these waits. Return whether one started.
    fn watch_released(&mut self) -> bool {
        let state = &self.state;
        let due = |(id, _): &(NodeId, _)| state.dependents_exist(id);
        let Some(at) = self.released.iter().position(due) else {
            return false;
        };
        let (node_id, applied) = self.released.remove(at);
        let entry = self.state.node_entry(&node_id).clone();
        let inputs_changed = self.state.inputs_changed(&node_id);
        let ctx = self.ctx.clone();
        let id = node_id.clone();
        self.nodes_in_flight += 1;
        let handle = self.tasks.spawn(async move {
            let out = wait_released(&ctx, &entry, applied, &inputs_changed).await;
            Done::Node(id, out)
        });
        self.kinds.insert(handle.id(), TaskKind::Node(node_id));
        true
    }

    /// Handle a task that was aborted or panicked. Only a panicked node task is
    /// immediately fatal here.
    async fn on_join_error(&mut self, join_err: tokio::task::JoinError) -> Result<(), DeployError> {
        let aborted = join_err.is_cancelled();
        match self.kinds.remove(&join_err.id()) {
            Some(TaskKind::Node(node_id)) => {
                self.nodes_in_flight -= 1;
                self.progress.clear(&node_id);
                if aborted {
                    let entry = self.state.node_entry(&node_id).clone();
                    self.result.cancelled += 1;
                    self.emit(DeployEvent::NodeStateChanged {
                        node: node_id.clone(),
                        kind: entry.kind,
                        verdict: Verdict::Cancelled {
                            because: CancelReason::External,
                        },
                        detail: None,
                    });
                    self.state.mark_terminal(&node_id, false);
                    return Ok(());
                }
                // A panic in a node task is an internal bug rather than a
                // cluster condition.
                let message = format!("a deploy task panicked: {join_err}");
                self.emit(DeployEvent::Stopped {
                    reason: message.clone(),
                });
                self.tasks.shutdown().await;
                self.abort_record(&message).await;
                Err(DeployError::Internal {
                    message,
                    partial: self.partial(),
                })
            }
            Some(TaskKind::Rediscovery) => {
                self.barrier.in_flight = false;
                self.progress.clear(&DISCOVERY_NODE);
                if !aborted {
                    let message = format!("discovery refresh task panicked: {join_err}");
                    self.discovery_failed = Some(message.clone());
                    self.halting = true;
                    self.halting_reason = Some(message);
                }
                Ok(())
            }
            Some(TaskKind::Checkpoint) | None => {
                self.checkpoints.in_flight = false;
                if !aborted {
                    self.emit(DeployEvent::BestEffortFailed {
                        what: "activation checkpoint".into(),
                        message: format!("task panicked: {join_err}"),
                    });
                }
                Ok(())
            }
        }
    }

    fn on_done(&mut self, done: Done) {
        match done {
            Done::Rediscovery(outcome) => {
                self.barrier.in_flight = false;
                self.progress.clear(&DISCOVERY_NODE);
                match outcome {
                    Ok(()) => {
                        for id in std::mem::take(&mut self.barrier.covered) {
                            self.state.promote_dependents(&id);
                        }
                        if !self.halting {
                            self.start_rediscovery_if_needed();
                        }
                    }
                    Err(message) => {
                        // Do not continue with a stale discovery view. Let
                        // in-flight nodes finish before halting.
                        self.discovery_failed = Some(message.clone());
                        self.halting = true;
                        self.halting_reason =
                            Some(format!("API rediscovery failed after CRD apply: {message}"));
                    }
                }
            }
            Done::Checkpoint(outcome) => {
                self.checkpoints.in_flight = false;
                if let Err(e) = outcome {
                    self.emit(DeployEvent::BestEffortFailed {
                        what: "activation checkpoint".into(),
                        message: e.to_string(),
                    });
                }
                self.start_checkpoint_if_due();
            }
            Done::Node(node_id, outcome) => {
                self.nodes_in_flight -= 1;
                self.progress.clear(&node_id);
                self.on_node(node_id, outcome);
                if !self.halting {
                    self.start_rediscovery_if_needed();
                }
                self.checkpoints.terminal();
                self.start_checkpoint_if_due();
            }
        }
    }

    /// Record a node's verdict and promote or cancel its dependents.
    fn on_node(&mut self, node_id: NodeId, outcome: NodeOutcome) {
        let entry = self.state.node_entry(&node_id).clone();
        match outcome {
            NodeOutcome::Applied(applied) => self.release(node_id, Some(applied)),
            NodeOutcome::Ready { apply_action } => {
                // A skipped Job whose live object succeeded is unchanged and
                // still belongs to this activation.
                self.push_skipped(&node_id, &entry);
                let detail = NodeDetail::Applied(apply_action.clone());
                self.node_ready(&node_id, &entry, &apply_action, detail);
            }
            NodeOutcome::PendingRestart {
                apply_action,
                stale,
                message,
            } => {
                self.push_skipped(&node_id, &entry);
                let detail = NodeDetail::PendingRestart { stale, message };
                self.node_ready(&node_id, &entry, &apply_action, detail);
            }
            NodeOutcome::Rerun {
                apply_action,
                reason,
            } => {
                let detail = NodeDetail::Rerun { reason };
                self.node_ready(&node_id, &entry, &apply_action, detail);
            }
            NodeOutcome::Replaced {
                apply_action,
                change,
            } => {
                let detail = NodeDetail::Replaced {
                    fields: change.fields,
                    owned: change.owned,
                    claims_unchanged: change.claims_unchanged,
                };
                self.node_ready(&node_id, &entry, &apply_action, detail);
            }
            NodeOutcome::Failed { detail, message } => {
                self.node_failed(&node_id, &entry, detail, message);
            }
            NodeOutcome::Cancelled => {
                self.result.cancelled += 1;
                self.emit(DeployEvent::NodeStateChanged {
                    node: node_id.clone(),
                    kind: entry.kind,
                    verdict: Verdict::Cancelled {
                        because: CancelReason::External,
                    },
                    detail: None,
                });
                self.state.mark_terminal(&node_id, false);
            }
        }
    }

    /// Record a `Skip` node that executed a task so it is stamped as unchanged.
    fn push_skipped(&mut self, node_id: &NodeId, entry: &PlanNodeEntry) {
        if matches!(entry.kind, TransitionKind::Skip)
            && let NodeId::Resource(rid) = node_id
        {
            self.skipped.push(rid.clone());
        }
    }

    /// Record a ready node. CRD-like nodes hold their dependents until the next
    /// discovery refresh completes; all other nodes promote their dependents
    /// immediately. An unchanged CRD was served before the run began, so its
    /// kinds are already in the discovery view and it needs no refresh.
    ///
    /// A node that changed the cluster, or depends on one that did, marks its
    /// dependents, so their readiness waits do not count a failure reported
    /// before the change ([`SchedulerState::pass_on_changes`]).
    fn node_ready(
        &mut self,
        node_id: &NodeId,
        entry: &PlanNodeEntry,
        apply_action: &ApplyAction,
        detail: NodeDetail,
    ) {
        let changed = matches!(apply_action, ApplyAction::Created | ApplyAction::Configured)
            || matches!(
                detail,
                NodeDetail::Rerun { .. } | NodeDetail::Replaced { .. }
            );
        self.state.pass_on_changes(node_id, changed);
        self.state.mark_on_cluster(node_id);
        self.checkpoints.count(apply_action, &mut self.result);
        self.emit(DeployEvent::NodeStateChanged {
            node: node_id.clone(),
            kind: entry.kind,
            verdict: Verdict::Ready,
            detail: Some(detail),
        });
        if is_crd_like(entry) && entry.kind != TransitionKind::Skip {
            self.state.mark_terminal_deferred(node_id);
            self.barrier.awaiting.push(node_id.clone());
        } else {
            self.state.mark_terminal(node_id, true);
        }
    }

    fn node_failed(
        &mut self,
        node_id: &NodeId,
        entry: &PlanNodeEntry,
        detail: NodeDetail,
        message: String,
    ) {
        self.result.failed += 1;
        if wrote_then_not_ready(entry, &detail) {
            self.result.failed_after_apply += 1;
            self.state.mark_on_cluster(node_id);
        }
        self.result.failures.push(NodeFailure {
            node: node_id.clone(),
            message: message.clone(),
        });
        self.checkpoints.failed += 1;
        self.state.mark_terminal(node_id, false);

        // Dry runs persist nothing, so promote dependents even when a
        // predecessor fails so all validation errors surface in a single preview.
        let cancelled = if self.dry_run {
            self.state.promote_dependents(node_id);
            Vec::new()
        } else {
            self.state.cascade_cancel(node_id)
        };
        // The failure line says what the failure cost before the cancelled
        // dependents are listed one by one. Only dependents that had work to
        // do count: an unchanged dependent was never going to be deployed.
        let undone = cancelled
            .iter()
            .filter(|id| runs_task(self.state.node_entry(id)))
            .count();
        let mut full = message.clone();
        match undone {
            0 => {}
            1 => full = with_sentence(&full, "Kix did not deploy the object that depends on it."),
            n => {
                full = with_sentence(
                    &full,
                    &format!("Kix did not deploy the {n} objects that depend on it."),
                )
            }
        }
        let last_check = self.checks_build
            && entry.kind == TransitionKind::Skip
            && !self.state.is_checked(node_id);
        if last_check {
            self.result.failed_last_checks += 1;
        }
        if is_checked_unchanged(entry) {
            let dependency_changed = !self.state.inputs_changed(node_id).is_empty();
            full = with_sentence(
                &full,
                &next_step_for_unchanged(
                    entry,
                    dependency_changed,
                    self.config.names_flags && !last_check,
                ),
            );
        }
        self.emit(DeployEvent::NodeStateChanged {
            node: node_id.clone(),
            kind: entry.kind,
            verdict: Verdict::Failed { message: full },
            detail: Some(detail),
        });
        let because = match node_id {
            NodeId::Resource(rid) => CancelReason::PredecessorFailed(rid.clone()),
            NodeId::Synthetic(_) => CancelReason::External,
        };
        for dep_id in cancelled {
            let dep_entry = self.state.node_entry(&dep_id).clone();
            self.result.cancelled += 1;
            self.emit(DeployEvent::NodeStateChanged {
                node: dep_id,
                kind: dep_entry.kind,
                verdict: Verdict::Cancelled {
                    because: because.clone(),
                },
                detail: None,
            });
        }

        // `--on-error continue` deploys what does not depend on a failure.
        // After the last write nothing is left to deploy, so a failed check
        // ends the run under either policy, and its record is not current.
        if (self.config.on_error == OnErrorPolicy::Stop || last_check) && !self.halting {
            self.halting = true;
            self.halting_reason = Some(format!("{}{message}", super::stream::HALTED_ON_FAILURE));
        }
    }

    /// Spawn a discovery refresh if any CRDs have become ready since the last
    /// refresh and no refresh is already running.
    fn start_rediscovery_if_needed(&mut self) {
        if self.barrier.in_flight || self.barrier.awaiting.is_empty() {
            return;
        }
        self.barrier.covered = std::mem::take(&mut self.barrier.awaiting);
        self.barrier.in_flight = true;
        self.emit(DeployEvent::CrdRediscovery);
        self.progress
            .set_stands_for(&DISCOVERY_NODE, &self.barrier.covered);
        self.progress.set_phase(&DISCOVERY_NODE, Phase::Discovery);
        let resources = self.resources.clone();
        let handle = self.tasks.spawn(async move {
            let refreshed = resources.rediscover().await;
            Done::Rediscovery(refreshed.map_err(|e| e.to_string()))
        });
        self.kinds.insert(handle.id(), TaskKind::Rediscovery);
    }

    /// Spawn a checkpoint write once [`CHECKPOINT_BATCH`] terminal verdicts
    /// have accumulated since the last checkpoint and none is in flight.
    fn start_checkpoint_if_due(&mut self) {
        let Some(record) = &self.record else {
            return;
        };
        let checkpoints = &mut self.checkpoints;
        if checkpoints.in_flight || checkpoints.since_last < CHECKPOINT_BATCH {
            return;
        }
        checkpoints.since_last = 0;
        checkpoints.in_flight = true;
        let record = record.clone();
        let (applied, failed) = (checkpoints.applied, checkpoints.failed);
        let handle = self.tasks.spawn(async move {
            Done::Checkpoint(record.checkpoint(applied, failed, false).await)
        });
        self.kinds.insert(handle.id(), TaskKind::Checkpoint);
    }

    /// Mark the Activation record as `Failed` when the deploy stops without
    /// finalizing, and emit an event if the status write fails.
    ///
    /// Every early return after `begin` calls this because an interrupted run
    /// may have already applied part of its closure, and the `Failed` record
    /// tells the next deploy to fold those changes into its plan.
    async fn abort_record(&self, reason: &str) {
        self.write_applied().await;
        self.mark_stopped(reason).await;
    }

    /// Mark the Activation record as stopped ([`DeployRecord::abort`]), and
    /// emit an event if the status write fails.
    async fn mark_stopped(&self, reason: &str) {
        let Some(record) = &self.record else {
            return;
        };
        let failed =
            match tokio::time::timeout(INLINE_BEST_EFFORT_TIMEOUT, record.abort(reason)).await {
                Ok(Ok(())) => return,
                Ok(Err(e)) => e.to_string(),
                Err(_) => format!("no answer within {}s", INLINE_BEST_EFFORT_TIMEOUT.as_secs()),
            };
        self.emit(DeployEvent::BestEffortFailed {
            what: "activation abort".into(),
            message: failed,
        });
    }

    /// Write the applied hashes of every object the run applied, and carry
    /// the current record's hashes into the run's revisions, before the run
    /// tidies notes or finalizes. Finalizing supersedes the current record,
    /// whose revisions the cleanup then deletes, so a hash that is not
    /// written now is lost. A failed write stops the run with its record
    /// marked as stopped, and the previous record stays current with its
    /// revisions. An object whose hash was not written has no applied hash,
    /// so the next deploy applies it again, writes the hashes, and
    /// finalizes.
    async fn record_applied(&mut self) -> Result<(), DeployError> {
        let Some(record) = self.record.clone() else {
            return Ok(());
        };
        let message =
            match tokio::time::timeout(INLINE_BEST_EFFORT_TIMEOUT, record.write_applied()).await {
                Ok(Ok(())) => return Ok(()),
                Ok(Err(e)) => e.to_string(),
                Err(_) => format!("no answer within {}s", INLINE_BEST_EFFORT_TIMEOUT.as_secs()),
            };
        let reason = format!("could not record applied hashes for this deploy: {message}");
        self.emit(DeployEvent::Stopped {
            reason: reason.clone(),
        });
        // The hashes stay unwritten, so the next deploy applies those
        // objects again, records their hashes, and finalizes.
        self.mark_stopped(&reason).await;
        Err(DeployError::AppliedNotRecorded {
            message,
            partial: self.result.clone(),
        })
    }

    /// Write the applied hashes of the objects the run applied to the
    /// revisions that name them ([`write_applied`]).
    async fn write_applied(&self) {
        if let Some(record) = &self.record {
            write_applied(record.as_ref(), self.observer.as_ref()).await;
        }
    }

    /// Finish the node phase by assigning a terminal verdict to every remaining
    /// node, writing the final checkpoint, and returning an error if the run
    /// was cancelled, lost discovery, or halted on failure.
    async fn close_out(&mut self) -> Result<(), DeployError> {
        // Check the cancel token in case cancellation arrived just as the last
        // node completed.
        if self.config.cancel.is_cancelled() && !self.cancelling {
            self.cancelling = true;
            self.halting = true;
            self.halting_reason = Some(cancel_reason(self.config));
        }

        // A released node left here has a dependent that was not deployed, so
        // its controller may never judge it.
        if !self.cancelling {
            for (node_id, applied) in std::mem::take(&mut self.released) {
                let entry = self.state.node_entry(&node_id).clone();
                if applied.is_none() {
                    self.unchanged(&node_id, &entry);
                    continue;
                }
                let message = NOT_CHECKED.to_string();
                let detail = NodeDetail::ReadinessFailed {
                    message: message.clone(),
                    missing_keys: Vec::new(),
                    output: Vec::new(),
                };
                self.node_failed(&node_id, &entry, detail, message);
            }
        }

        // The run stopped before it checked these.
        let unchecked = std::mem::take(&mut self.unchecked);
        for node_id in unchecked.into_iter().chain(self.last_checks.split_off(0)) {
            let entry = self.state.node_entry(&node_id).clone();
            self.unchanged(&node_id, &entry);
        }

        // Emit a `Cancelled` verdict for every remaining node so renderers do
        // not leave rows in `Pending` and summary counts match the plan size.
        if self.halting {
            for node_id in self.state.non_terminal() {
                let entry = self.state.node_entry(&node_id).clone();
                self.result.cancelled += 1;
                self.emit(DeployEvent::NodeStateChanged {
                    node: node_id.clone(),
                    kind: entry.kind,
                    verdict: Verdict::Cancelled {
                        because: CancelReason::External,
                    },
                    detail: None,
                });
                self.state.mark_terminal(&node_id, false);
            }
        }

        if self.cancelling {
            let reason = self
                .halting_reason
                .take()
                .unwrap_or_else(|| "cancelled".to_string());
            self.emit(DeployEvent::Stopped {
                reason: reason.clone(),
            });
            self.abort_record(&reason).await;
            return Err(DeployError::Cancelled {
                reason,
                partial: self.partial(),
            });
        }

        self.final_checkpoint().await;

        if let Some(message) = self.discovery_failed.take() {
            let reason = self
                .halting_reason
                .take()
                .unwrap_or_else(|| message.clone());
            self.emit(DeployEvent::Stopped { reason });
            self.abort_record(&message).await;
            return Err(DeployError::DiscoveryFailed {
                message,
                partial: self.partial(),
            });
        }

        if self.halting {
            let reason = self
                .halting_reason
                .take()
                .unwrap_or_else(|| "halting".into());
            self.emit(DeployEvent::Stopped {
                reason: reason.clone(),
            });
            self.abort_record(&reason).await;
            let count = self.result.failed;
            return Err(DeployError::NodesFailed {
                count,
                partial: self.partial(),
            });
        }
        Ok(())
    }

    /// Write the final checkpoint if any verdicts accumulated since the last
    /// periodic checkpoint.
    async fn final_checkpoint(&self) {
        let Some(record) = &self.record else {
            return;
        };
        let checkpoints = &self.checkpoints;
        if checkpoints.since_last == 0 && checkpoints.applied + checkpoints.failed == 0 {
            return;
        }
        match tokio::time::timeout(
            INLINE_BEST_EFFORT_TIMEOUT,
            record.checkpoint(checkpoints.applied, checkpoints.failed, true),
        )
        .await
        {
            Ok(Ok(())) => {}
            Ok(Err(e)) => self.emit(DeployEvent::BestEffortFailed {
                what: "activation checkpoint".into(),
                message: e.to_string(),
            }),
            Err(_) => self.emit(DeployEvent::BestEffortFailed {
                what: "activation checkpoint".into(),
                message: format!("no answer within {}s", INLINE_BEST_EFFORT_TIMEOUT.as_secs()),
            }),
        }
    }

    /// Abort the deployment record and return `true` if any nodes were
    /// cancelled and left unapplied.
    ///
    /// Under `--on-error=continue`, a failed node cancels its transitive
    /// dependents without setting `halting`. Finalizing such a run would mark
    /// the record `Degraded`, which is treated as the cluster's current state
    /// and would cause the next deploy of the same closure to skip nodes that
    /// were never attempted.
    ///
    /// This check must run before stamping skipped resources or pruning
    /// orphans. Because the new record is marked `Failed` and the previous
    /// activation remains `Active`, pruning here would delete resources that
    /// the active closure still depends on.
    async fn stop_partial_closure(&self) -> bool {
        if self.dry_run || self.result.cancelled == 0 {
            return false;
        }
        let reason = format!(
            "{} failed, {} never attempted",
            self.result.failed, self.result.cancelled
        );
        self.emit(DeployEvent::Stopped {
            reason: reason.clone(),
        });
        self.abort_record(&reason).await;
        true
    }

    /// Write the migration write to each object the run did not apply that
    /// the plan lists for it ([`super::migration_write`]): the unchanged
    /// objects of the build and the orphans the run keeps. Such an object
    /// gets no apply, so this is its one write.
    ///
    /// The write is best-effort. An object it did not reach keeps the
    /// metadata an older Kix wrote, which no reader needs any more, and the
    /// next deploy plans the write again. Failures are counted and reported
    /// rather than failing a deploy that otherwise succeeded.
    async fn migrate_unchanged(&mut self) {
        if self.record.is_none() {
            return;
        }
        let candidates: Vec<ResourceId> = self
            .skipped
            .iter()
            .chain(self.orphan_rids)
            .cloned()
            .collect();
        if candidates.is_empty() {
            return;
        }
        let mut failures = 0usize;
        for chunk in candidates.chunks(self.config.concurrency.max(1)) {
            let mut set = JoinSet::new();
            for rid in chunk {
                let resources = self.resources.clone();
                let rid = rid.clone();
                set.spawn(async move {
                    match tokio::time::timeout(
                        INLINE_BEST_EFFORT_TIMEOUT,
                        resources.migrate_unchanged(&rid),
                    )
                    .await
                    {
                        Ok(Ok(written)) => Ok(written),
                        Ok(Err(e)) => Err((rid, e.to_string())),
                        Err(_) => Err((
                            rid,
                            format!("no answer within {}s", INLINE_BEST_EFFORT_TIMEOUT.as_secs()),
                        )),
                    }
                });
            }
            while let Some(joined) = set.join_next().await {
                if let Ok(Err((rid, e))) = joined {
                    failures += 1;
                    tracing::warn!(resource = %rid.display_id(), error = %e, "could not update Kix metadata on unchanged resource");
                }
            }
        }
        if failures > 0 {
            self.emit(DeployEvent::BestEffortFailed {
                what: "metadata of unchanged resources".into(),
                message: format!(
                    "{failures} of {} could not be updated; the deploy itself is unaffected and the next deploy will retry them",
                    candidates.len()
                ),
            });
        }
    }

    /// Give up this Kix cluster's fields on each orphan another Kix cluster
    /// still deploys ([`ResourceIo::release`]). A release that fails leaves
    /// the object in `left`, so the record's kept-orphans revision names it
    /// and the next deploy finds it and tries again.
    async fn release_shared(&mut self, left: &mut Vec<ResourceId>) {
        if self.record.is_none() {
            return;
        }
        let mut failed = Vec::new();
        for rid in self.resources.releases() {
            let released =
                tokio::time::timeout(INLINE_BEST_EFFORT_TIMEOUT, self.resources.release(&rid))
                    .await;
            let message = match released {
                Ok(Ok(_)) => continue,
                Ok(Err(e)) => e,
                Err(_) => format!(
                    "{}: no answer within {}s",
                    rid.display_id(),
                    INLINE_BEST_EFFORT_TIMEOUT.as_secs()
                ),
            };
            failed.push(message);
            left.push(rid);
        }
        if !failed.is_empty() {
            self.emit(DeployEvent::BestEffortFailed {
                what: "objects another Kix cluster still deploys".into(),
                message: format!(
                    "{}; recorded in the kept-orphans list so the next deploy will retry releasing field ownership",
                    failed.join("; ")
                ),
            });
        }
    }

    /// Return the objects of `prunable` whose delete deletes data, or may:
    /// the plan's judgement when it made one, and otherwise the same
    /// judgement made here, with the volume each claim is bound to read
    /// through the same function the plan uses.
    async fn prune_deletes_data(&self, prunable: &[ResourceId]) -> Vec<ResourceId> {
        if let Some(judged) = &self.prune_deletes_data {
            return prunable
                .iter()
                .filter(|rid| judged.contains(*rid))
                .cloned()
                .collect();
        }
        let judged = crate::cluster::migrate::judge_deletes(prunable, &self.prior.manifests);
        let mut deletes_data = Vec::new();
        for rid in prunable {
            let Some(j) = judged.get(rid) else { continue };
            if !j.held.may_hold() {
                continue;
            }
            let volume = crate::cluster::migrate::read_claim_volume(&*self.resources, rid).await;
            if j.deletes_data(volume.as_ref()) {
                deletes_data.push(rid.clone());
            }
        }
        deletes_data
    }

    /// Prune orphaned resources after all plan nodes reach a terminal
    /// verdict, or before the first node runs under [`Ending::PruneFirst`].
    /// Returns the prunable orphans that remain on the cluster so
    /// finalization can record them and their source builds.
    ///
    /// The orphans are deleted through [`DeleteOrder::walk`], and each delete
    /// waits for its object to be gone. An object still there after the wait
    /// fails the run, stays recorded as an orphan, and holds back the orphans
    /// it depends on, which the next prune deletes. When the cancel token
    /// fires during the prune, every orphan not deleted counts as cancelled.
    async fn prune(&mut self) -> Vec<ResourceId> {
        let prune = self.prune;
        let effective_orphans: Vec<ResourceId> = self.orphan_rids.to_vec();
        let mut left: Vec<ResourceId> = if prune == PrunePolicy::Delete {
            Vec::new()
        } else {
            effective_orphans
                .iter()
                .filter(|rid| self.prior.keep.never_pruned(rid).is_none())
                .cloned()
                .collect()
        };
        if prune == PrunePolicy::Skip {
            // `--skip-orphan-check` writes nothing to orphans, so the
            // record lists the shared ones and the next deploy releases them.
            left.extend(self.resources.releases());
        } else {
            self.release_shared(&mut left).await;
        }
        if effective_orphans.is_empty() || prune == PrunePolicy::Skip {
            return left;
        }
        let mut order = prune_order(&effective_orphans, self.prior);
        let delete = prune == PrunePolicy::Delete;
        let (kept, prunable): (Vec<ResourceId>, Vec<ResourceId>) = order
            .ids()
            .iter()
            .cloned()
            .partition(|r| self.prior.keep.never_pruned(r).is_some());
        let deletes_data = self.prune_deletes_data(&prunable).await;
        self.emit(DeployEvent::PruneStart {
            count: prunable.len(),
            resources: prunable,
            kept,
            delete,
            deletes_data,
        });
        if prune == PrunePolicy::WarnOnly {
            return left;
        }
        let keep = &self.prior.keep;
        order.retain(|rid| keep.never_pruned(rid).is_none());
        if let Some(record) = &self.record
            && let Err(e) = record.before_prune().await
        {
            tracing::warn!(error = %e, "could not renew the deploy lock before pruning");
        }

        let resources = self.resources.clone();
        let observer = self.observer.clone();
        let progress = self.progress.clone();
        let (timeout, cancel) = (self.config.timeout, self.config.cancel.clone());
        let emit = |event: DeployEvent| {
            progress.touch();
            if let DeployEvent::NodeStateChanged { node, verdict, .. } = &event
                && verdict.is_terminal()
            {
                progress.finished(node);
                progress.clear(node);
            }
            observer.on_event(&event);
        };
        let state = |rid: &ResourceId, verdict: Verdict| DeployEvent::NodeStateChanged {
            node: NodeId::Resource(rid.clone()),
            kind: TransitionKind::Delete,
            verdict,
            detail: None,
        };
        let mut result = std::mem::take(&mut self.result);
        let path = DeletePath::Prune(if self.config.names_flags {
            Runner::Cli
        } else {
            Runner::Operator
        });
        // Objects another Kix cluster still deploys: what they depend on is
        // kept, without blocking anything.
        let mut shared: HashSet<ResourceId> = HashSet::new();
        // The explanation of a delete that did not finish goes with the first
        // one only, so many stuck objects make one explanation.
        let mut explained = false;
        let controllers = Arc::new(order.controllers().clone());
        let propagations: HashMap<ResourceId, kube::api::PropagationPolicy> = order
            .ids()
            .iter()
            .map(|rid| (rid.clone(), order.propagation(rid)))
            .collect();
        let start = |rid: &ResourceId| {
            let propagation = propagations[rid].clone();
            let (resources, observer, progress, cancel, controllers) = (
                resources.clone(),
                observer.clone(),
                progress.clone(),
                cancel.clone(),
                controllers.clone(),
            );
            let rid = rid.clone();
            async move {
                let deleted = match tokio::time::timeout(
                    INLINE_BEST_EFFORT_TIMEOUT,
                    resources.prune(&rid, propagation),
                )
                .await
                {
                    Ok(outcome) => outcome.map_err(|e| e.to_string()),
                    Err(_) => Err(format!(
                        "no answer within {}s",
                        INLINE_BEST_EFFORT_TIMEOUT.as_secs()
                    )),
                };
                match deleted {
                    Ok(kept @ Pruned::Kept(_)) => Pruning::Kept(kept),
                    // This cluster's object is still on the cluster, so the
                    // prune did not do what was asked.
                    Ok(changed @ Pruned::Changed(_)) => Pruning::Unfinished(Unfinished::Failed(
                        changed.kept_reason().unwrap_or_default(),
                    )),
                    Ok(pruned) => match pruned.deleting() {
                        Some(uid) => {
                            let waited = wait_gone(
                                &*resources,
                                &observer,
                                &progress,
                                &rid,
                                uid,
                                controllers.get(&rid).map_or(&[], Vec::as_slice),
                                timeout,
                                &cancel,
                            )
                            .await;
                            match waited {
                                Ok(()) => Pruning::Gone { already: None },
                                Err(unfinished) => Pruning::Unfinished(unfinished),
                            }
                        }
                        None => Pruning::Gone {
                            already: pruned.already_gone(),
                        },
                    },
                    Err(message) => Pruning::Unfinished(Unfinished::Failed(message)),
                }
            }
        };
        order
            .walk(
                self.config.concurrency,
                &cancel,
                start,
                // Every object still on the cluster after its delete attempt
                // holds back what it depends on.
                |p| matches!(p, Pruning::Unfinished(_) | Pruning::Kept(_)),
                |rid, walked| match walked {
                    Walked::Done(Pruning::Gone { already }) => {
                        match already {
                            Some(_) => result.already_gone += 1,
                            None => result.pruned += 1,
                        }
                        emit(DeployEvent::NodeStateChanged {
                            node: NodeId::Resource(rid.clone()),
                            kind: TransitionKind::Delete,
                            verdict: Verdict::Ready,
                            detail: already.map(|why| NodeDetail::AlreadyGone(why.to_string())),
                        });
                    }
                    Walked::Done(Pruning::Kept(outcome)) => {
                        // An object shared with another Kix cluster is
                        // managed by that cluster.
                        shared.insert(rid.clone());
                        emit(DeployEvent::PruneKept {
                            resource: rid.clone(),
                            reason: outcome.kept_reason().unwrap_or_default(),
                        });
                    }
                    Walked::Done(Pruning::Unfinished(
                        unfinished @ (Unfinished::Failed(_) | Unfinished::Stuck { .. }),
                    )) => {
                        let (message, detail) = match unfinished {
                            Unfinished::Stuck { stuck, message } => {
                                let message = if explained {
                                    message
                                } else {
                                    explained = true;
                                    format!("{message}\n\n{}", readiness::stuck_explanation(path))
                                };
                                let detail =
                                    NodeDetail::deletion_unfinished(&stuck, message.clone());
                                (message, Some(detail))
                            }
                            Unfinished::Failed(message) => (message, None),
                            Unfinished::Cancelled => (String::new(), None),
                        };
                        left.push(rid.clone());
                        result.failed += 1;
                        result.failures.push(NodeFailure {
                            node: NodeId::Resource(rid.clone()),
                            message: message.clone(),
                        });
                        emit(DeployEvent::NodeStateChanged {
                            node: NodeId::Resource(rid.clone()),
                            kind: TransitionKind::Delete,
                            verdict: Verdict::Failed { message },
                            detail,
                        });
                    }
                    Walked::Done(Pruning::Unfinished(Unfinished::Cancelled))
                    | Walked::NotStarted => {
                        left.push(rid.clone());
                        result.cancelled += 1;
                        emit(state(
                            rid,
                            Verdict::Cancelled {
                                because: CancelReason::External,
                            },
                        ));
                    }
                    Walked::HeldBack(stuck) => {
                        left.push(rid.clone());
                        if !shared.contains(stuck) {
                            result.kept += 1;
                        }
                        emit(DeployEvent::PruneKept {
                            resource: rid.clone(),
                            reason: readiness::held_back_reason(
                                rid,
                                stuck,
                                path,
                                shared.contains(stuck),
                            ),
                        });
                    }
                    Walked::Cycle => {
                        left.push(rid.clone());
                        result.kept += 1;
                        emit(DeployEvent::PruneKept {
                            resource: rid.clone(),
                            reason: readiness::cycle_reason(rid),
                        });
                    }
                },
            )
            .await;
        self.result = result;
        left
    }

    /// Stop a run that was cancelled while it pruned: report it, mark the
    /// record `Failed` as a cancel during the node phase does, and return the
    /// error. Returns `Ok` when the prune was not cancelled.
    async fn stop_if_cancelled(&mut self) -> Result<(), DeployError> {
        if self.result.cancelled == 0 || !self.config.cancel.is_cancelled() {
            return Ok(());
        }
        let reason = cancel_reason(self.config);
        self.emit(DeployEvent::Stopped {
            reason: reason.clone(),
        });
        self.abort_record(&reason).await;
        Err(DeployError::Cancelled {
            reason,
            partial: self.partial(),
        })
    }

    /// End a run of the part of a build that `kix deploy --only` selected.
    /// A failed node marks the record `Failed` with the failure, as a run of
    /// the whole build that stops does. Otherwise the record is marked
    /// `Partial`. A record that could not be marked fails the run, as
    /// a failed finalize does.
    async fn end_partial(self) -> Result<DeployResult, DeployError> {
        if self.result.failed > 0 {
            let reason = format!("{} failed", self.result.failed);
            self.emit(DeployEvent::Stopped {
                reason: reason.clone(),
            });
            self.abort_record(&reason).await;
            return Ok(self.result);
        }
        let Some(record) = &self.record else {
            return Ok(self.result);
        };
        let failed =
            match tokio::time::timeout(INLINE_BEST_EFFORT_TIMEOUT, record.end_partial()).await {
                Ok(Ok(())) => return Ok(self.result),
                Ok(Err(e)) => e.to_string(),
                Err(_) => format!("no answer within {}s", INLINE_BEST_EFFORT_TIMEOUT.as_secs()),
            };
        Err(DeployError::FinalizeFailed {
            message: failed,
            partial: self.result,
        })
    }

    /// Finalize the Activation record unless the run was a dry run. `left`
    /// names the orphans the prune left on the cluster.
    ///
    /// The plan decides whether a run starts, and a run that starts has
    /// begun its record, so every run finalizes. A run whose writes all
    /// turned out unneeded still finalizes. Its record may name converted
    /// revisions or leave out an object it handed over, and only the
    /// kept-orphans revision written here names what stays on the cluster.
    async fn finalize(self, left: Vec<ResourceId>) -> Result<DeployResult, DeployError> {
        let never_pruned: Vec<ResourceId> = self
            .orphan_rids
            .iter()
            .filter(|rid| self.prior.keep.never_pruned(rid).is_some())
            .cloned()
            .collect();
        let r = &self.result;
        if let Some(record) = &self.record {
            match tokio::time::timeout(
                INLINE_BEST_EFFORT_TIMEOUT,
                record.finalize(
                    r.failed > 0,
                    Left {
                        orphans: &left,
                        never_pruned: &never_pruned,
                        prior: self.prior,
                    },
                ),
            )
            .await
            {
                Ok(Ok(Some(f))) => self.emit(DeployEvent::Finalized {
                    activation: f.activation,
                    previous: f.previous,
                }),
                Ok(Ok(None)) => {}
                // Fail if the record could not be finalized so the caller does
                // not cache the build as the cluster's active state.
                Ok(Err(e)) => {
                    return Err(DeployError::FinalizeFailed {
                        message: e.to_string(),
                        partial: self.result,
                    });
                }
                Err(_) => {
                    return Err(DeployError::FinalizeFailed {
                        message: format!(
                            "no answer within {}s",
                            INLINE_BEST_EFFORT_TIMEOUT.as_secs()
                        ),
                        partial: self.result,
                    });
                }
            }
        }
        Ok(self.result)
    }
}

/// How one prune delete ended.
enum Pruning {
    /// The object is gone. `already` says why when there was nothing to
    /// delete ([`Pruned::already_gone`]).
    Gone { already: Option<&'static str> },
    /// The prune guard kept the object.
    Kept(Pruned),
    /// The object may still be on the cluster.
    Unfinished(Unfinished),
}

/// Why a prune delete did not finish.
enum Unfinished {
    /// The cancel token fired during the wait.
    Cancelled,
    /// The delete failed, with the message to report.
    Failed(String),
    /// The object was still being deleted when the wait ended, with the
    /// message to report.
    Stuck {
        stuck: readiness::Stuck,
        message: String,
    },
}

/// Wait for the orphan `rid` with uid `uid`, deleted by this prune or
/// already being deleted, to be gone, within `timeout`. Report what it waits
/// for each time that changes. When the wait ends with the object still
/// there, read each of `controllers`, the workloads its kind names, so the
/// message says whether they run.
#[allow(clippy::too_many_arguments)]
async fn wait_gone(
    resources: &dyn ResourceIo,
    observer: &Arc<dyn DeployObserver>,
    progress: &Progress,
    rid: &ResourceId,
    uid: Option<&str>,
    controllers: &[ResourceId],
    timeout: Duration,
    cancel: &CancelToken,
) -> Result<(), Unfinished> {
    let node = NodeId::Resource(rid.clone());
    progress.set_phase(&node, Phase::Deletion);
    let last = std::sync::Mutex::new(String::new());
    // Each read of the object counts as activity, as a readiness poll does.
    // The wait has its own budget, so the watchdog's stall warning would only
    // repeat a wait that the `Waiting` events already describe, such as a
    // foreground delete whose owned objects Kubernetes is still removing.
    let on_status = |status: &str| {
        progress.set_status(&node, status);
        progress.touch();
        let Ok(mut last) = last.lock() else {
            return;
        };
        if *last == status {
            return;
        }
        *last = status.to_string();
        observer.on_event(&DeployEvent::NodeStateChanged {
            node: NodeId::Resource(rid.clone()),
            kind: TransitionKind::Delete,
            verdict: Verdict::Running,
            detail: Some(NodeDetail::ReadinessProgress(status.to_string())),
        });
    };
    match resources
        .wait_gone(rid, uid, timeout, cancel, &on_status)
        .await
    {
        Ok(Deletion::Gone) => Ok(()),
        Ok(Deletion::Stuck(mut stuck)) => {
            for id in controllers {
                stuck.controllers.push(read_controller(resources, id).await);
            }
            let message = readiness::stuck_message(rid, &stuck);
            Err(Unfinished::Stuck { stuck, message })
        }
        Ok(Deletion::Cancelled) => Err(Unfinished::Cancelled),
        Err(e) => Err(Unfinished::Failed(format!(
            "Kix deleted {rid}, then could not read it to confirm that it is gone, so the delete failed: {e}"
        ))),
    }
}

/// Read the controller `id` through `resources` and return what Kix found.
pub(crate) async fn read_controller(
    resources: &dyn ResourceIo,
    id: &ResourceId,
) -> readiness::Controller {
    let live = tokio::time::timeout(INLINE_BEST_EFFORT_TIMEOUT, resources.get_live(id))
        .await
        .map_err(|_| format!("no answer within {}s", INLINE_BEST_EFFORT_TIMEOUT.as_secs()))
        .and_then(|read| read.map_err(|e| e.to_string()))
        .and_then(|live| {
            live.map(serde_json::from_value::<kube::api::DynamicObject>)
                .transpose()
                .map_err(|e| e.to_string())
        });
    readiness::Controller {
        id: id.clone(),
        state: readiness::controller_state(id, live),
    }
}

/// Return whether `entry` is an unchanged node the scheduler ran a task for
/// only to check its live object. Such a node fails only through that check.
/// A skipped Job is not one: its own failure message already gives the next
/// step.
fn is_checked_unchanged(entry: &PlanNodeEntry) -> bool {
    entry.kind == TransitionKind::Skip && !plan::skip_reads_live(entry)
}

/// Return the next step after an unchanged object failed its check. An
/// import marker names its target, since the marker itself is fine. When
/// this deploy changed something the object depends on
/// (`dependency_changed`), the failure message names those objects, and the
/// fix may lie in them. `names_flags` adds the `--on-error continue`
/// alternative.
fn next_step_for_unchanged(
    entry: &PlanNodeEntry,
    dependency_changed: bool,
    names_flags: bool,
) -> String {
    let step = match (&entry.meta.import_target, &entry.id) {
        (Some(target), _) => {
            let ns = target
                .namespace
                .as_deref()
                .map(|ns| format!("@{ns}"))
                .unwrap_or_default();
            format!(
                "Fix {}/{}{ns}, or whatever creates it, and deploy again",
                target.kind, target.name
            )
        }
        (None, id) if dependency_changed => {
            format!("Fix {id} or the changed objects it depends on, then deploy again")
        }
        (None, id) => format!("Fix {id} and deploy again"),
    };
    if names_flags {
        format!(
            "{step}, or pass --on-error continue to deploy the objects that do not depend on it."
        )
    } else {
        format!("{step}.")
    }
}

/// Return the cancellation reason from the cancel token, or `"cancelled"`.
fn cancel_reason(config: &SchedulerConfig) -> String {
    config
        .cancel
        .reason()
        .unwrap_or_else(|| "cancelled".to_string())
}

/// Run [`run_deploy`] against `ScriptedOps` for testing without a live cluster.
#[cfg(any(test, feature = "test-util"))]
pub async fn run_scripted(
    ops: Arc<super::ops::scripted::ScriptedOps>,
    plan: DeployPlan,
    orphan_rids: &[ResourceId],
    old_manifests: &[serde_json::Value],
    ending: Ending,
    config: &SchedulerConfig,
    observer: Arc<dyn DeployObserver>,
) -> Result<DeployResult, DeployError> {
    run_deploy(
        Cluster::scripted(ops),
        plan,
        orphan_rids,
        &Prior::of_build(old_manifests.to_vec()),
        ending,
        config,
        observer,
    )
    .await
}

/// Aborts the wrapped task when dropped.
struct AbortOnDrop(tokio::task::JoinHandle<()>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// Return true when a node that failed with `detail` had written its object
/// first: an apply or a recreate whose object then failed readiness. A
/// readiness failure on an unchanged node wrote nothing.
fn wrote_then_not_ready(entry: &PlanNodeEntry, detail: &NodeDetail) -> bool {
    matches!(entry.kind, TransitionKind::Apply | TransitionKind::Replace)
        && matches!(
            detail,
            NodeDetail::ReadinessTimeout { .. } | NodeDetail::ReadinessFailed { .. }
        )
}

/// CRD barrier state.
#[derive(Default)]
struct CrdBarrier {
    /// Ready CRD nodes waiting for a discovery refresh to start.
    awaiting: Vec<NodeId>,
    /// CRD nodes covered by the currently running discovery refresh.
    covered: Vec<NodeId>,
    in_flight: bool,
}

/// Checkpoint counters and in-flight state.
#[derive(Default)]
struct Checkpoints {
    applied: usize,
    failed: usize,
    since_last: usize,
    in_flight: bool,
}

impl Checkpoints {
    fn count(&mut self, action: &ApplyAction, result: &mut DeployResult) {
        match action {
            ApplyAction::Created => {
                result.created += 1;
                self.applied += 1;
            }
            ApplyAction::Configured => {
                result.configured += 1;
                self.applied += 1;
            }
            ApplyAction::Unchanged | ApplyAction::Skipped => {
                result.unchanged += 1;
            }
        }
    }

    fn terminal(&mut self) {
        self.since_last += 1;
    }
}
