//! Build, plan, and deploy a cluster activation.
//!
//! [`super::plan::prepare`] builds and runs [`kix::plan::Planner`], which
//! compares the new build against the active cluster closures by Kubernetes
//! identity (`kind`, `namespace`, and `name`) and identity hash without
//! querying live objects. This module renders the plan, prompts for
//! confirmation, applies the dependency graph, and prunes authorized orphans in
//! reverse dependency order.

mod observer;
mod saved_plan;
pub(crate) mod stops;
#[cfg(test)]
mod tests;
pub(crate) mod withdrawn;

use std::io::Write;
use std::sync::Arc;
use std::time::Duration;

use miette::{IntoDiagnostic, Result, miette};
use serde_json::Value;

use crate::cli::{DeployArgs, GroupBy, LogFormat, OnError};
use crate::client;
use crate::exit::Exit;
use crate::output;
use crate::plan;
use kix::cluster::activation::Records;
use kix::cluster::apply::RerunReason;
use kix::cluster::binding;
use kix::cluster::head::{HeadRead, Lock, Purpose};
use kix::cluster::readiness;
use kix::cluster::scheduler::{self, OnErrorPolicy, PrunePolicy, SchedulerConfig};
use kix::cluster::stops::LastWrite;
use kix::cluster::stream::{DeployObserver, DeployResult, NodeId};
use kix::plan::document::{AdmissionRefusal, Plan, PlanFlags, RefusalReason};
use kix::plan::{CheckedPlan, Connected, LastRuns, Planned, Start, Target, Unproven, Work};

use super::CommandContext;
use super::operator::Reconciled;
use super::plan::{document, dry_run, flags_of, prepare, print_text, scheduler_config};

use self::observer::*;
pub(crate) use self::observer::{Previous, StreamCliObserver, held_back};
#[cfg(test)]
pub(crate) use self::saved_plan::ComparisonResponse;
use self::saved_plan::*;

pub fn run(args: &DeployArgs, ctx: &mut CommandContext) -> Result<Exit> {
    let saved = match &args.saved_plan {
        Some(path) => Some(load_saved_plan(
            path,
            &flags_of(&args.plan),
            &args.plan.cluster,
        )?),
        None => None,
    };
    if args.dry_run {
        withdrawn::warn();
        return match &saved {
            Some(s) => check_saved_plan(s, &args.plan, ctx),
            None => super::plan::run(&args.plan, None, ctx),
        };
    }
    if args.operator {
        refuse_only_by_operator(args)?;
        refuse_ignored_by_operator(args)?;
        return run_operator(args, ctx);
    }

    // When `--plan` is set, use the planning flags recorded in the saved plan
    // rather than `args.plan`.
    let flags = saved
        .as_ref()
        .map_or_else(|| flags_of(&args.plan), |s| s.flags.clone());
    let settle = kix::plan::Settle {
        command: Command::Deploy.invocation(),
        purpose: Purpose::Deploy,
    };
    let Some(mut p) = prepare(&args.plan, flags, Some(settle), ctx)? else {
        // The build is empty, so Kix never connects and the log has no
        // `kubernetes` line.
        if args.log_format == LogFormat::Json {
            super::deploy_log::JsonObserver::new().nothing_to_apply(0);
        }
        return Ok(Exit::Success);
    };
    // A cluster that has never run a required stop must deploy it first,
    // and a cluster a newer minor of Kix deployed refuses this one.
    if let Some(from) = stops::check(&args.plan.cluster, &last_write(&p), stops::Writer::Deploy)? {
        p.note_downgrade(&from);
    }
    if let Some(version) = withdrawn::check(&args.plan.cluster, stops::Writer::Deploy)? {
        p.note_withdrawn_kix(&version);
    }
    let sops = p.sops_sources(false).map_err(|e| miette!("{e}"))?;
    p.annotate_record(&args.record_annotations)
        .map_err(|e| miette!("{e}"))?;

    // A saved plan is compared first, because a stale plan is exit 4 whatever
    // the current build would migrate.
    if saved.is_none() && !migration_gate(&p, Command::Deploy, Runner::Cli) {
        return Ok(Exit::Failure);
    }

    let doc = preview(&mut p, ctx, args.yes, Command::Deploy)?;

    // Refuse to apply when a saved plan no longer matches the current plan.
    if let Some(s) = &saved {
        let mut comparison = kix::plan::saved::compare(&s.reviewed, &doc);
        comparison.plan_sha256 = Some(s.sha256.clone());
        eprintln!();
        eprint!(
            "{}",
            plan::render::render_comparison(&comparison, &s.reviewed, &s.path, &s.cluster)
        );
        if !comparison.matches {
            return Ok(Exit::StalePlan);
        }
        if !migration_gate(&p, Command::Deploy, Runner::Cli) {
            return Ok(Exit::Failure);
        }
    }

    // Under `--on-error continue` the run applies everything else.
    if args.on_error == OnError::Stop && refused(&doc, Command::Deploy) {
        return Ok(Exit::Failure);
    }

    let cluster = p.build.graph().cluster_name.clone();
    let active_hash = p.baseline.active_hash().map(str::to_string);

    // A plan made from the local cache (`--offline`) has not read its Jobs,
    // so it decides once the run connects.
    let start = p
        .connected
        .as_ref()
        .map(|c| decide(&p.checked, &c.last_runs));
    if let (Some(connected), Some(Start::Nothing { unchanged })) = (&p.connected, start) {
        say_nothing_to_apply(
            &p.checked,
            unchanged,
            active_hash.as_deref(),
            args.log_format,
            &connected.connection,
        );
        return Ok(Exit::Success);
    }

    // Build the deployment receipt before confirmation so dirty source state
    // is visible in the prompt.
    let receipt = ctx.receipts.of_build(&p.build, &ctx.global.flake);

    print_warnings(&ctx.receipts.warnings(&receipt));

    // A build that assumes several nodes leaves most replicas Pending on a
    // one-node cluster, so stop before anything is applied.
    if let Some(client) = p.client()
        && single_node_refused(ctx, client, p.build.graph())
    {
        return Ok(Exit::Failure);
    }

    // Check whether cluster nodes carry the labels referenced by topology
    // spread rules when a pre-confirm client is available.
    if let Some(client) = p.client()
        && !output::quiet()
    {
        report_topology_labels(ctx, client, p.new_manifests());
    }

    if !confirm(Command::Deploy, &cluster, args.yes, &doc)? {
        log_declined(&p, args.log_format);
        return Ok(Exit::Success);
    }

    if let (Some(connected), Some(Start::Supersede { unchanged })) = (&p.connected, start) {
        ctx.runtime()?.block_on(supersede(
            &connected.client,
            &p.checked,
            Command::Deploy,
            connected.head.as_ref(),
        ))?;
        say_nothing_to_apply(
            &p.checked,
            unchanged,
            active_hash.as_deref(),
            args.log_format,
            &connected.connection,
        );
        return Ok(Exit::Success);
    }

    let previous = if args.plan.offline {
        Previous::Unknown
    } else {
        match p.baseline.active() {
            Some(record) => Previous::Active(record.name.clone()),
            None => Previous::FirstDeploy,
        }
    };
    let options = RunOptions {
        timeout: parse_timeout(args.timeout.as_deref())?,
        on_error: args.on_error,
        log_format: args.log_format,
        group_by: args.group_by,
    };
    let cached_baseline = if args.plan.offline { active_hash } else { None };
    let end = run_planned(
        ctx,
        Command::Deploy,
        p,
        &options,
        Some(receipt),
        sops,
        previous,
        cached_baseline.as_deref(),
    )?;
    Ok(Exit::failure_if(!end.succeeded))
}

/// The command that runs a plan. `kix deploy` and `kix rollback` share every
/// step after the plan, and differ in the words they print and the flags
/// they offer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Command {
    Deploy,
    Rollback,
}

impl Command {
    /// Return the noun that starts the command's summary lines.
    pub(crate) fn noun(self) -> &'static str {
        match self {
            Command::Deploy => "Deploy",
            Command::Rollback => "Rollback",
        }
    }

    /// Return what a user types to run the command.
    pub(crate) fn invocation(self) -> &'static str {
        match self {
            Command::Deploy => "kix deploy",
            Command::Rollback => "kix rollback",
        }
    }

    /// Return why the command holds the deploy lock.
    pub(crate) fn purpose(self) -> Purpose {
        match self {
            Command::Deploy => Purpose::Deploy,
            Command::Rollback => Purpose::Rollback,
        }
    }

    /// Return whether the command takes `--on-error`, so its messages may
    /// suggest it.
    fn takes_on_error(self) -> bool {
        self == Command::Deploy
    }

    fn unconfirmed(self) -> output::Unconfirmed {
        match self {
            Command::Deploy => output::Unconfirmed::Deploy,
            Command::Rollback => output::Unconfirmed::Rollback,
        }
    }
}

/// How a run is carried out. `kix deploy` takes these as flags; `kix
/// rollback` uses [`RunOptions::rollback`].
pub(crate) struct RunOptions {
    pub timeout: Duration,
    pub on_error: OnError,
    pub log_format: LogFormat,
    pub group_by: GroupBy,
}

impl RunOptions {
    /// Return the settings of a rollback, which takes none of these flags.
    /// It stops at the first failure, because a rollback that goes on past
    /// one leaves the cluster between two builds.
    pub(crate) fn rollback() -> Self {
        RunOptions {
            timeout: readiness::DEFAULT_TIMEOUT,
            on_error: OnError::Stop,
            log_format: LogFormat::Pretty,
            group_by: GroupBy::Namespace,
        }
    }
}

/// Check the plan's writes with the apiserver as a dry run when Kix is
/// connected and the plan writes or prunes, then build the plan document and
/// print it. The dry run decrypts the build's SOPS Secrets, as the run does.
/// `skips_prompt` says the command will not ask to go on, which lets `-q`
/// hide the plan. `command` is the run the plan is for.
pub(crate) fn preview(
    p: &mut Planned,
    ctx: &CommandContext,
    skips_prompt: bool,
    command: Command,
) -> Result<Plan> {
    let writes = p
        .checked
        .plan()
        .nodes()
        .iter()
        .any(|n| n.action.written().is_some());
    let report = match p.client() {
        Some(client) if writes || !p.checked.orphans().is_empty() => {
            let client = client.clone();
            Some(dry_run(p, false, client, ctx)?)
        }
        _ => None,
    };
    let doc = document(p, report.as_ref(), false);
    if output::shows_prompt_subject(skips_prompt) {
        print_text(
            p,
            &doc,
            ctx.global.verbose > 0,
            &command.noun().to_lowercase(),
        );
    }
    Ok(doc)
}

/// Return true, after saying why and what to do, when the dry run in `doc`
/// shows writes the cluster would refuse, so `command` stops before it
/// writes anything.
pub(crate) fn refused(doc: &Plan, command: Command) -> bool {
    if !doc.stops() {
        return false;
    }
    eprintln!();
    eprintln!(
        "{}",
        output::red(&format!(
            "{} stopped: one or more changes failed the dry run. Nothing was applied to the cluster.",
            command.noun()
        ))
    );
    for line in stop_advice(doc, command) {
        eprintln!("{}", output::yellow(&line));
    }
    true
}

/// Ask whether to go on with `command` on `cluster`, unless `yes` is set,
/// and return false when the user declines. Refuse when no one can answer.
/// The lines before the question name each object whose delete deletes
/// data in the plan `doc`, and say when the run raises the Kix version
/// recorded on the cluster. Without a question, the lines are still printed.
pub(crate) fn confirm(command: Command, cluster: &str, yes: bool, doc: &Plan) -> Result<bool> {
    let noun = command.noun().to_lowercase();
    for line in reminders(doc, &noun) {
        output::progress_text(&format!("\n{line}\n"));
    }
    if yes {
        return Ok(true);
    }
    if !output::is_interactive() {
        return Err(output::refuse_unconfirmed(command.unconfirmed(), cluster));
    }
    output::progress_text(&format!("\nProceed with {noun}? [y/N] "));
    std::io::stdout().flush().into_diagnostic()?;
    let mut input = String::new();
    std::io::stdin().read_line(&mut input).into_diagnostic()?;
    let input = input.trim().to_lowercase();
    if input != "y" && input != "yes" {
        output::progress_text(&format!(
            "{} cancelled. Nothing was applied to the cluster.\n",
            command.noun()
        ));
        return Ok(false);
    }
    Ok(true)
}

/// Return the lines [`confirm`] prints before it asks, colored: data the
/// run deletes, then the Kix version it raises.
pub(crate) fn reminders(doc: &Plan, noun: &str) -> Vec<String> {
    let data =
        crate::plan::render::data_loss_reminder(doc, noun).map(|l| output::red(&l).into_owned());
    let raise =
        crate::plan::render::kix_raise_reminder(doc, noun).map(|l| output::yellow(&l).into_owned());
    data.into_iter().chain(raise).collect()
}

/// Run the plan of `p` for `command` with `options`, print how the run
/// ended, and save the build as this machine's copy of the cluster's build
/// once the run's record became current. `receipt` is the provenance the
/// record gets; a rollback passes `None` and keeps the receipt its target
/// record already has. `cached_baseline` is the identity hash an
/// `--offline` plan was made against.
#[allow(clippy::too_many_arguments)]
pub(crate) fn run_planned(
    ctx: &CommandContext,
    command: Command,
    p: Planned,
    options: &RunOptions,
    receipt: Option<Value>,
    sops: kix::build_source::SopsSources,
    previous: Previous,
    cached_baseline: Option<&str>,
) -> Result<RunEnd> {
    let cluster = p.build.graph().cluster_name.clone();
    let global = ctx.global.clone();
    // A plan made offline is made again once the deploy connects, from the
    // same manifests.
    let offline_manifests = p.connected.is_none().then(|| p.new_manifests().to_vec());
    let offline = offline_manifests.as_deref().map(|manifests| Offline {
        build: &p.build,
        manifests,
    });
    let end = ctx.runtime()?.block_on(run_deploy_async(
        command,
        options,
        &global,
        &ctx.session(),
        p.checked,
        &cluster,
        receipt,
        p.connected,
        offline,
        cached_baseline,
        previous,
        sops,
    ))?;

    // Update the local activation cache only when this build's record became
    // current. Caching a build whose deploy left nodes unattempted would cause
    // soft `kix gc` to treat the live resources as garbage and the next
    // `--offline` plan to skip unapplied nodes.
    if end.current
        && p.build.is_local()
        && let Err(e) = kix::eval::store::save_activation_path(&cluster, &p.build.graph().built_via)
    {
        tracing::warn!(
            "could not save the local build path; later commands may be unable to find this deployment: {e}"
        );
    }
    Ok(end)
}

/// Return what the Kix that wrote to the cluster last was, as the plan of
/// `p` read it: the deploy lock's writer, or the Active record's receipt.
pub(crate) fn last_write(p: &Planned) -> LastWrite {
    let writer = p
        .connected
        .as_ref()
        .and_then(|c| c.head.as_ref())
        .and_then(|h| h.writer.as_ref());
    LastWrite::of(writer, p.baseline.active())
}

/// End the JSON log of a declined deploy with its summary line, so a
/// program reading it can tell a declined deploy from one that died before
/// it printed.
fn log_declined(p: &Planned, log_format: LogFormat) {
    if log_format == LogFormat::Json {
        let json = super::deploy_log::JsonObserver::new();
        if let Some(connected) = &p.connected {
            json.kubernetes(&connected.connection);
        }
        json.declined();
    }
}

/// Decide what a deploy or rollback of `checked` does
/// ([`CheckedPlan::start`]), before it asks to go on. Write nothing. When a
/// run starts only to report or read Jobs, say so. The plan above it says
/// why a run that writes no object checks them all ([`checks_line`]).
pub(crate) fn decide(checked: &CheckedPlan, last_runs: &LastRuns) -> Start {
    let start = checked.start(last_runs);
    if start == Start::Run && checked.work(last_runs) == Work::JobsOnly {
        say_failed_jobs(last_runs);
    }
    start
}

/// Return the line that says why a run checks every object although it
/// writes none, from [`CheckedPlan::unproven`].
pub(crate) fn checks_line(unproven: Option<Unproven>) -> Option<&'static str> {
    unproven.map(|why| match why {
        Unproven::NotActive => {
            "No objects need to be written, but this build is not yet recorded as the active deployment. Kix checks that every object is ready, then records it."
        }
        Unproven::Unfinished => {
            "No objects need to be written, but the last deploy of this build did not confirm that every object is ready. Kix checks them now."
        }
    })
}

/// Mark Superseded the failed records the plan of `checked` folded in, for
/// a confirmed deploy or rollback that starts as [`Start::Supersede`]. The
/// write holds the deploy lock, bound to `head`, the lock the plan read.
pub(crate) async fn supersede(
    client: &kube::Client,
    checked: &CheckedPlan,
    command: Command,
    head: Option<&HeadRead>,
) -> Result<()> {
    let lock = super::lock::take(
        client,
        checked.cluster(),
        command.invocation(),
        command.purpose(),
        None,
        head.map(|h| h.generation),
    )
    .await?;
    let superseded = checked.supersede_failed(&lock.guarded(client)).await;
    super::lock::release(&lock).await;
    say_superseded(superseded);
    Ok(())
}

fn say_superseded(superseded: usize) {
    if superseded > 0 {
        crate::say!(
            "  {} Marked {superseded} earlier failed deployment record(s) Superseded (nothing left to change).",
            output::dim("="),
        );
    }
}

/// Say why a run whose plan writes and prunes nothing still starts:
/// `last_runs` lists the unchanged Jobs whose last run failed, or says Kix
/// could not read every Job.
fn say_failed_jobs(last_runs: &LastRuns) {
    match last_runs {
        LastRuns::Read { failed } if failed.is_empty() => {}
        LastRuns::Read { failed } => {
            let names: Vec<String> = failed.iter().map(|r| r.to_string()).collect();
            crate::say!(
                "{} nothing changed, but {} Job(s) failed on the last run and are reported as failed: {}",
                output::yellow("↻"),
                failed.len(),
                names.join(", "),
            );
        }
        LastRuns::Unreadable => crate::say!(
            "{} nothing changed; Kix checks the live Jobs during the deploy, reruns any failed Job with {}, and reports any other failed Job",
            output::yellow("↻"),
            kix::manifest::keys::RERUN,
        ),
    }
}

/// Run `checked` against `target` for `kix deploy` or `kix rollback`, under
/// `lock`, and keep this machine's copy of the kept orphans in step with
/// what the run's finalize wrote for Kix cluster `cluster`. An interrupt
/// cancels the run, which then marks its Activation record Failed instead of
/// leaving it Deploying. The caller releases `lock`.
#[allow(clippy::too_many_arguments)]
pub(crate) async fn run_plan(
    checked: CheckedPlan,
    target: Target,
    lock: Arc<Lock>,
    receipt: Option<Value>,
    config: SchedulerConfig,
    observer: Arc<dyn DeployObserver>,
    cluster: &str,
) -> (Result<DeployResult, scheduler::DeployError>, RunEnd) {
    crate::interrupt::cancel_on_interrupt(&config.cancel);
    let partial = !checked.flags().only.is_empty();
    let result = checked.run(target, lock, receipt, config, observer).await;
    let end = RunEnd::of(&result);
    // A deploy with `--only` never makes its record current, so this
    // machine keeps the build it had as the cluster's build.
    let end = RunEnd {
        current: end.current && !partial,
        ..end
    };
    // The record lists kept orphans in a revision, so no plan needs the
    // builds an earlier release kept GC roots for.
    if end.current {
        kix::plan::baseline::sync_kept_roots(cluster, &[]);
    }
    (result, end)
}

/// Outcome of a scheduler run for `kix deploy` or `kix rollback`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct RunEnd {
    /// Whether the command should exit 0. `run_deploy` returns `Ok` with
    /// non-zero failure counts under `--on-error continue` or when a prune
    /// delete fails. A prune that leaves this cluster's orphans on the
    /// cluster (`kept`) did not do what was asked, so it fails too.
    pub succeeded: bool,
    /// Whether the run's Activation record became current. An `Err` or any
    /// cancelled node marks the record Failed and leaves the previous
    /// activation current.
    pub current: bool,
}

impl RunEnd {
    pub(crate) fn of(result: &Result<DeployResult, scheduler::DeployError>) -> Self {
        match result {
            Ok(r) => RunEnd {
                succeeded: r.failed == 0 && r.cancelled == 0 && r.kept == 0,
                current: r.cancelled == 0,
            },
            Err(_) => RunEnd {
                succeeded: false,
                current: false,
            },
        }
    }
}

impl<'a> Ended<'a> {
    /// Return how a run that did not succeed ended. Only a run that could
    /// not start its record ends with `BeginFailed`. Such a run applied
    /// nothing and never marks the record Failed, but the scheduler may not
    /// know whether the start landed.
    pub(crate) fn of(result: &'a Result<DeployResult, scheduler::DeployError>) -> Self {
        match result {
            Err(scheduler::DeployError::BeginFailed { record, .. }) => match record {
                scheduler::RecordStart::NotStarted => Ended::NotStarted,
                scheduler::RecordStart::Unknown => Ended::StartUnknown,
            },
            Err(scheduler::DeployError::Cancelled { reason, .. }) => Ended::Interrupted(reason),
            _ => Ended::Failed,
        }
    }
}

/// Verify that the cached build used by `--offline` matches the
/// Active record of `cluster` in the connected Kubernetes context.
///
/// Because the local activation cache is keyed only by cluster name, deploying
/// a cluster with the same name in another context can overwrite it. Planning
/// against another environment's build would treat this cluster's resources as
/// orphans and prune them by name.
pub(super) async fn check_cached_baseline(
    records: Option<&Records>,
    cluster: &str,
    cached_hash: &str,
    context: Option<&str>,
) -> Result<()> {
    let active = match records {
        Some(records) => records.active(cluster).await.map_err(|e| miette!("{e}"))?,
        None => None,
    };
    let active_hash = active.as_ref().and_then(|a| a.identity_hash.as_deref());
    if active_hash == Some(cached_hash) {
        return Ok(());
    }
    let short = |h: &str| h[..8.min(h.len())].to_string();
    let cached = short(cached_hash);
    let next = match context {
        Some(context) => format!("kix deploy {cluster} --context {context}"),
        None => format!("kix deploy {cluster}"),
    };
    let Some(active) = active else {
        let (headline, label) = match context {
            Some(context) => (
                format!(
                    "cached build {cached} does not match context '{context}', which has no active deployment record"
                ),
                format!("Active on cluster ('{context}'):       none"),
            ),
            None => (
                format!(
                    "cached build {cached} does not match the cluster, which has no active deployment record"
                ),
                "Active on cluster:                     none".to_string(),
            ),
        };
        return Err(miette!(
            "{headline}\n  \
             Nothing was applied to the cluster.\n\n  \
             Planned offline against cached build:  {cached}\n  \
             {label}\n\n  \
             Why:\n    \
             Applying an offline plan built against {cached} when the cluster has no active deployment record would compare against the wrong baseline.\n\n  \
             Next:\n    \
             Run `{next}` without `--offline`."
        ));
    };
    let name = &active.name;
    let build = match (&active.identity_hash, &active.deployed_at) {
        (Some(h), Some(at)) if !at.is_empty() => format!(" (build {}, deployed at {at})", short(h)),
        (Some(h), _) => format!(" (build {})", short(h)),
        (None, Some(at)) if !at.is_empty() => format!(" (deployed at {at})"),
        (None, _) => String::new(),
    };
    let (headline, label) = match context {
        Some(context) => (
            format!(
                "cached build {cached} does not match the active deployment on context '{context}'"
            ),
            format!("Active on cluster ('{context}'):       {name}{build}"),
        ),
        None => (
            format!("cached build {cached} does not match the active deployment on the cluster"),
            format!("Active on cluster:                     {name}{build}"),
        ),
    };
    Err(miette!(
        "{headline}\n  \
         Nothing was applied to the cluster.\n\n  \
         Planned offline against cached build:  {cached}\n  \
         {label}\n\n  \
         Why:\n    \
         Applying a plan made against {cached} would compare against the wrong build: objects belonging to {name} could be treated as orphans and deleted.\n\n  \
         Next:\n    \
         Run `{next}` without `--offline`."
    ))
}

/// Reject pre-flight errors before writing to the cluster: an Activation record
/// name already used by a different build, or namespaced resources missing a
/// namespace.
pub(crate) async fn refuse_before_writing(
    checked: &CheckedPlan,
    records: Option<&Records>,
    discovery: &[(kube::discovery::ApiResource, kube::discovery::Scope)],
) -> Result<()> {
    if let (Some(name), Some(hash)) = (
        checked.activation_name(),
        checked.activation_identity_hash(),
    ) && let Some(records) = records
    {
        refuse_name_taken(records, name, hash).await?;
    }
    refuse_namespaceless(discovery, checked.plan())
}

/// Reject an Activation record name that already exists on the cluster with a
/// different identity hash.
pub(super) async fn refuse_name_taken(records: &Records, name: &str, hash: &str) -> Result<()> {
    if let Some(found) = records
        .identity_hash_of(name)
        .await
        .map_err(|e| miette!("{e}"))?
        && found != hash
    {
        return Err(miette!(
            "deployment record '{name}' already exists on the cluster for a different build\n  \
             Nothing was applied to the cluster.\n\n  \
             Existing record '{name}' on cluster:  {found}\n  \
             This build:                           {hash}\n\n  \
             Why:\n    \
             The record name '{name}' is written into this build, and the cluster already has a record with that name for another build hash.\n\n  \
             Next:\n    \
             Inspect the existing record on the cluster to see what created it:\n      \
             kubectl get {}/{name} -o yaml",
            kix::manifest::keys::ACTIVATIONS_CRD,
        ));
    }
    Ok(())
}

/// Reject namespaced resources in `plan` that have no `metadata.namespace`.
pub(super) fn refuse_namespaceless(
    discovery: &[(kube::discovery::ApiResource, kube::discovery::Scope)],
    plan: &kix::cluster::scheduler::DeployPlan,
) -> Result<()> {
    let namespaceless = kix::cluster::apply::namespaceless(
        discovery,
        plan.nodes().iter().filter_map(|n| match &n.id {
            NodeId::Resource(rid) => Some(rid),
            _ => None,
        }),
    );
    if namespaceless.is_empty() {
        return Ok(());
    }
    Err(miette!(
        "{}",
        namespaceless
            .iter()
            .map(|rid| kix::cluster::apply::ApplyError::NoNamespace {
                resource: rid.display_id()
            }
            .to_string())
            .collect::<Vec<_>>()
            .join("\n")
    ))
}

/// Say that the deploy has nothing to apply, how many objects are
/// unchanged, and whether its build is the one the record `active_hash`
/// names. Under `--log-format json` the log still names the Kubernetes
/// cluster and ends with a summary line, so a program reading it can tell
/// this run from one that died before it printed anything.
fn say_nothing_to_apply(
    checked: &CheckedPlan,
    unchanged: usize,
    active_hash: Option<&str>,
    log_format: LogFormat,
    connection: &binding::Connection,
) {
    if log_format == LogFormat::Json {
        let json = super::deploy_log::JsonObserver::new();
        json.kubernetes(connection);
        json.nothing_to_apply(unchanged);
    }
    match (checked.activation_identity_hash(), active_hash) {
        (Some(new), Some(old)) if new == old => crate::say!(
            "{} This build ({}...) matches the active deployment. Nothing to apply ({unchanged} unchanged).",
            output::dim("="),
            &new[..8.min(new.len())],
        ),
        _ => crate::say!("Nothing to apply ({unchanged} unchanged)."),
    }
}

/// Return true, after saying why and what to do, when `graph` leaves
/// `cluster.capabilities.multiNode` unset and the Kubernetes cluster has one
/// node pods can run on ([`kix::cluster::topology::single_node_refusal`]).
/// When the account may not list nodes, say so and go on.
fn single_node_refused(
    ctx: &CommandContext,
    client: &kube::Client,
    graph: &kix::eval::store_graph::StoreGraph,
) -> bool {
    use kix::cluster::topology::{NodesOutcome, list_nodes, single_node_refusal};

    if !graph.multi_node_unset {
        return false;
    }
    let Ok(runtime) = ctx.runtime() else {
        return false;
    };
    match runtime.block_on(list_nodes(client)) {
        Ok(NodesOutcome::Listed(nodes)) => {
            match single_node_refusal(&graph.cluster_name, true, &nodes) {
                Some(text) => {
                    eprintln!();
                    eprintln!("{}", output::red(&text));
                    true
                }
                None => false,
            }
        }
        Ok(NodesOutcome::Forbidden) => {
            crate::say!(
                "{}",
                output::dim(
                    "note: node count not checked (cluster.capabilities.multiNode is unset); this account may not list nodes"
                )
            );
            false
        }
        Err(e) => {
            crate::say!(
                "{} could not list nodes to check node count: {}",
                output::yellow("warn:"),
                kix::cluster::errors::describe(&e)
            );
            false
        }
    }
}

/// Warn before confirmation when cluster nodes lack the labels required by
/// `topologySpreadConstraints`, when a workload has more replicas than its
/// hard spread lets the nodes hold, or when its running pods already share a
/// node beyond that spread and keep data there.
///
/// The compiler cannot inspect live cluster nodes or pods. A missing label
/// under `DoNotSchedule`, or too few nodes for the replicas, leaves pods
/// unschedulable until readiness times out. A pod held to its node by its
/// volume, beside a sibling, stays Pending and stops the rollout.
fn report_topology_labels(ctx: &CommandContext, client: &kube::Client, manifests: &[Value]) {
    use kix::cluster::topology::{NodesOutcome, assess, assess_replica_fit, list_nodes};

    let keys = kix::cluster::topology::topology_keys(manifests);
    if keys.is_empty() {
        return;
    }
    // The caller made a client, so the runtime exists and this cannot fail.
    let Ok(runtime) = ctx.runtime() else {
        return;
    };
    match runtime.block_on(list_nodes(client)) {
        Ok(NodesOutcome::Listed(nodes)) => {
            for finding in assess(&keys, &nodes) {
                let tag = if finding.is_warning() {
                    output::yellow("warn:")
                } else {
                    output::dim("note:")
                };
                crate::say!("{tag} {}", finding.describe());
            }
            for overflow in assess_replica_fit(manifests, &nodes) {
                crate::say!("{} {}", output::yellow("warn:"), overflow.describe());
            }
            report_shared_domains(runtime, client, manifests, &nodes);
        }
        Ok(NodesOutcome::Forbidden) => {
            crate::say!(
                "{}",
                output::dim("note: topology labels not checked; this account may not list nodes")
            );
        }
        Err(e) => {
            crate::say!(
                "{} could not list nodes to check topology labels: {}",
                output::yellow("warn:"),
                kix::cluster::errors::describe(&e)
            );
        }
    }
}

/// Warn when the running pods of a workload already share a node or zone
/// beyond the plan's hard spread and one of them keeps data on its node.
fn report_shared_domains(
    runtime: &tokio::runtime::Runtime,
    client: &kube::Client,
    manifests: &[Value],
    nodes: &[kix::cluster::topology::NodeLabels],
) {
    use kix::cluster::topology::{
        PodsOutcome, assess_shared_domains, host_keys, list_live_pods, shared_domain_namespaces,
    };

    let namespaces = shared_domain_namespaces(manifests);
    if namespaces.is_empty() {
        return;
    }
    let host_keys = host_keys(nodes);
    match runtime.block_on(list_live_pods(client, &namespaces, &host_keys)) {
        Ok(PodsOutcome::Listed {
            pods,
            claims_checked,
        }) => {
            for shared in assess_shared_domains(manifests, nodes, &pods) {
                crate::say!("{} {}", output::yellow("warn:"), shared.describe());
            }
            if !claims_checked {
                crate::say!(
                    "{}",
                    output::dim(
                        "note: PersistentVolumeClaims not checked for node-bound storage; this account may not list PersistentVolumeClaims or PersistentVolumes"
                    )
                );
            }
        }
        Ok(PodsOutcome::Forbidden) => {
            crate::say!(
                "{}",
                output::dim(
                    "note: running pods not checked against topology spread; this account may not list pods"
                )
            );
        }
        Err(e) => {
            crate::say!(
                "{} could not list pods to check topology spread: {}",
                output::yellow("warn:"),
                kix::cluster::errors::describe(&e)
            );
        }
    }
}

/// Return the height of the tui view that `KIX_TUI_HEIGHT` sets, or `None`
/// for the default.
fn tui_height() -> Option<u16> {
    let value = std::env::var("KIX_TUI_HEIGHT").ok()?;
    match value.trim().parse::<u16>() {
        Ok(rows) if rows > 0 => Some(rows),
        _ => {
            eprintln!(
                "{} KIX_TUI_HEIGHT is {value:?}, which is not a positive number of rows. Kix uses the default height. Set KIX_TUI_HEIGHT to a positive number of rows, or unset it.",
                output::yellow("warning:"),
            );
            None
        }
    }
}

/// The build of a plan made offline (`--offline`), and the manifests the
/// plan was made from, which the deploy plans again from once it connects.
struct Offline<'a> {
    build: &'a kix::build_source::InstallableBuild,
    manifests: &'a [Value],
}

/// Execute the deploy plan in `checked` using the flags recorded when `checked`
/// was built.
#[allow(clippy::too_many_arguments)]
async fn run_deploy_async(
    command: Command,
    options: &RunOptions,
    global: &crate::cli::GlobalArgs,
    session: &kix::cluster::session::LazySession,
    mut checked: CheckedPlan,
    cluster_name: &str,
    receipt: Option<Value>,
    connected: Option<Connected>,
    offline: Option<Offline<'_>>,
    cached_baseline: Option<&str>,
    previous: Previous,
    sops: kix::build_source::SopsSources,
) -> Result<RunEnd> {
    // Reuse the pre-confirm client, which the plan ran the target checks
    // through and read the Jobs with, or connect now and run the checks.
    let mut expect = connected
        .as_ref()
        .and_then(|c| c.head.as_ref())
        .map(|h| h.generation);
    let (client, connection, offline_runs) = match connected {
        Some(c) => (c.client, c.connection, None),
        None => {
            let session = client::connect(session)
                .await
                .map_err(|e| miette!("failed to connect to cluster: {e}"))?;
            let (client, connection) = (session.client().clone(), session.connection().clone());
            checked
                .target_checks()
                .run(&client, &connection, &|event| plan::progress::print(event))
                .await
                .map_err(|e| miette!("{e}"))?;
            // The plan is made again from the live cluster, and the run uses
            // it if it matches the confirmed one. It binds the run to the
            // lock generation it read.
            let replanned = match &offline {
                Some(offline) => Some({
                    let report = |event: kix::plan::PlanEvent<'_>| plan::progress::print(event);
                    kix::plan::Planner::new(checked.flags().clone(), &report)
                        .settling(kix::plan::Settle {
                            command: command.invocation(),
                            purpose: command.purpose(),
                        })
                        .recheck(
                            &checked,
                            offline.build,
                            offline.manifests,
                            client.clone(),
                            connection.clone(),
                        )
                        .await
                        .map_err(|e| miette!("{e}"))?
                }),
                None => None,
            };
            if let Some(replanned) = replanned {
                if !migrations_pass(
                    &replanned.migration_pairs,
                    &replanned.checked,
                    cluster_name,
                    command,
                    Runner::Cli,
                ) {
                    return Ok(RunEnd {
                        succeeded: false,
                        current: false,
                    });
                }
                checked = replanned.checked;
                expect = replanned.connected.head.as_ref().map(|h| h.generation);
                if !output::quiet() {
                    plan::print_shared(checked.shared_orphans());
                    plan::print_reruns(checked.plan(), &[RerunReason::LastRunFailed]);
                    plan::print_replaces(&checked.pkg_diff().replaces, true);
                }
                crate::say!(
                    "{} Checked against the live cluster: the live plan writes, replaces, and deletes the same objects you confirmed.",
                    output::dim("="),
                );
                let c = replanned.connected;
                (c.client, c.connection, Some(c.last_runs))
            } else {
                // Filter orphans shared with other Kix clusters, and read the Jobs.
                let (_, shared) =
                    kix::plan::keep_shared(&client, cluster_name, checked.orphans().to_vec())
                        .await
                        .map_err(|e| miette!("{e}"))?;
                checked.keep_shared(&shared);
                if !output::quiet() {
                    plan::print_shared(&shared);
                }
                // The plan read the cache, so it learns the last runs of its
                // Jobs only now.
                let last_runs = checked
                    .read_last_runs(&client)
                    .await
                    .map_err(|e| miette!("{e}"))?;
                if !output::quiet() {
                    plan::print_reruns(checked.plan(), &[RerunReason::LastRunFailed]);
                }
                (client, connection, Some(last_runs))
            }
        }
    };

    // Only one run at a time changes the Kix cluster. A plan made while
    // connected binds the run to the generation it read; one made from the
    // cache binds to none.
    let lock = super::lock::take(
        &client,
        cluster_name,
        command.invocation(),
        command.purpose(),
        checked.activation_name().map(str::to_string),
        expect,
    )
    .await?;
    let end = run_locked(
        command,
        options,
        global,
        checked,
        cluster_name,
        receipt,
        client,
        connection,
        offline_runs,
        cached_baseline,
        previous,
        sops,
        lock.clone(),
    )
    .await;
    super::lock::release(&lock).await;
    end
}

/// Carry out [`run_deploy_async`] once the run holds `lock`.
#[allow(clippy::too_many_arguments)]
async fn run_locked(
    command: Command,
    options: &RunOptions,
    global: &crate::cli::GlobalArgs,
    mut checked: CheckedPlan,
    cluster_name: &str,
    receipt: Option<Value>,
    client: kube::Client,
    connection: binding::Connection,
    offline_runs: Option<LastRuns>,
    cached_baseline: Option<&str>,
    previous: Previous,
    sops: kix::build_source::SopsSources,
    lock: Arc<Lock>,
) -> Result<RunEnd> {
    let target = Target::connect(client, sops)
        .await
        .map_err(|e| miette!("{e}"))?;
    let discovery = target.discovery();

    // Open `Records` again to enforce the domain migration gate. When
    // `--offline` is used, planning reads the local cache without
    // contacting the cluster, so this is the first point that blocks pruning
    // retired CRDs and cascading their Activation records.
    let records = Records::open(target.client(), discovery)
        .map_err(|e| miette!("{e}"))?
        .into_records();

    if let Some(hash) = cached_baseline {
        let context = match &connection {
            binding::Connection::Context { name, .. } => name.as_deref(),
            binding::Connection::InCluster => None,
        };
        check_cached_baseline(records.as_ref(), cluster_name, hash, context).await?;
        // A plan from the cache does not know which Kix wrote to the cluster
        // last, so the deploy checks it now, before it applies anything.
        let active = match &records {
            Some(records) => records
                .active(cluster_name)
                .await
                .map_err(|e| miette!("{e}"))?,
            None => None,
        };
        stops::check_offline(
            cluster_name,
            &LastWrite::of(lock.status().writer.as_ref(), active.as_ref()),
        )?;
        if let Some(active) = &active {
            checked.note_last_deploy(active);
        }
    }

    // A plan made without connecting (`--offline`) learns only now whether
    // it has anything to do: it had not read its Jobs, and orphans another
    // Kix cluster deploys were still in its prune.
    // The deploy is confirmed and holds the lock, so it supersedes here.
    if let Some(last_runs) = &offline_runs
        && let start @ (Start::Nothing { unchanged } | Start::Supersede { unchanged }) =
            decide(&checked, last_runs)
    {
        if matches!(start, Start::Supersede { .. }) {
            say_superseded(
                checked
                    .supersede_failed(&lock.guarded(target.client()))
                    .await,
            );
        }
        say_nothing_to_apply(
            &checked,
            unchanged,
            cached_baseline,
            options.log_format,
            &connection,
        );
        return Ok(RunEnd {
            succeeded: true,
            current: false,
        });
    }
    // The plan printed before the deploy connected could not say this.
    if offline_runs.is_some()
        && let Some(line) = checks_line(checked.unproven())
    {
        crate::say!("{} {line}", output::dim("="));
    }

    refuse_before_writing(&checked, records.as_ref(), discovery).await?;

    let on_error = match options.on_error {
        OnError::Stop => OnErrorPolicy::Stop,
        OnError::Continue => OnErrorPolicy::Continue,
    };

    let config = scheduler_config(options.timeout, on_error, command.takes_on_error());

    let interactive = output::is_interactive();
    let use_tui = options.log_format == LogFormat::Tui && interactive;
    let tui_driver = if use_tui {
        let axis = match options.group_by {
            GroupBy::Namespace => super::graph_stream::GroupAxis::Namespace,
            GroupBy::Package => super::graph_stream::GroupAxis::Package,
        };
        match super::graph_stream::GraphStreamDriver::spawn(
            cluster_name.to_string(),
            config.cancel.clone(),
            tui_height(),
            axis,
            super::graph_stream::GlyphStyle::detect(),
        ) {
            Ok(d) => Some(d),
            Err(e) => {
                eprintln!(
                    "{} {e}. Falling back to plain output",
                    output::yellow("warn: failed to start the tui view:"),
                );
                None
            }
        }
    } else {
        None
    };

    // In JSON log mode, emit a final NDJSON summary object instead of a text
    // summary line.
    let json_log = (tui_driver.is_none() && options.log_format == LogFormat::Json)
        .then(|| Arc::new(super::deploy_log::JsonObserver::new()));
    if let Some(json) = &json_log {
        json.kubernetes(&connection);
    }
    let observer: Arc<dyn DeployObserver> = match (&tui_driver, &json_log) {
        (Some(d), _) => d.observer(),
        (None, Some(json)) => json.clone(),
        (None, None)
            if matches!(options.log_format, LogFormat::Pretty | LogFormat::Tui) && interactive =>
        {
            Arc::new(StreamCliObserver {
                verbose: global.verbose > 0,
                cluster: cluster_name.to_string(),
            })
        }
        (None, None) => Arc::new(super::deploy_log::LineObserver {
            verbose: global.verbose > 0,
            cluster: cluster_name.to_string(),
        }),
    };

    let record = checked.activation_name().map(str::to_string);
    let only = checked.flags().only.clone();
    let needed = checked.needed().to_vec();
    let applied = checked.applied_instances();
    let left_alone = checked.left_alone();
    // What the prune will delete, read before the run takes the plan, so the
    // summary can say which objects of a kind that left the build it left.
    let leaving = (checked.flags().prune == PrunePolicy::Delete)
        .then(|| (checked.kinds_leaving(), checked.orphans().to_vec()))
        .filter(|(kinds, _)| !kinds.is_empty());
    let pruned_first = checked.flags().prune_first;
    let left_client = target.client().clone();
    let (result, end) = run_plan(
        checked,
        target,
        lock,
        receipt,
        config,
        observer,
        cluster_name,
    )
    .await;

    // Drop the TUI before printing the summary so it lands in normal scrollback.
    drop(tui_driver);

    let counts = match &result {
        Ok(r) => r,
        Err(e) => e.partial(),
    };
    let left: Vec<(String, kix::plan::document::LeftBehind)> = match leaving {
        Some((kinds, orphans)) => {
            let deleting = orphans.into_iter().collect();
            let mut found = super::plan::left_behind(&left_client, &kinds, &deleting).await;
            kinds
                .iter()
                .filter_map(|(declarer, _)| Some((declarer.display_id(), found.remove(declarer)?)))
                .collect()
        }
        None => Vec::new(),
    };
    match &json_log {
        Some(json) => json.summary(
            counts,
            false,
            end.succeeded,
            &applied,
            left.iter().map(|(_, l)| l.clone()).collect(),
        ),
        None if end.succeeded && !only.is_empty() => {
            println!();
            println!(
                "{}",
                observer::partial_closing(
                    counts,
                    &observer::PartialClosing {
                        cluster: cluster_name,
                        record: record.as_deref(),
                        previous: &previous,
                        only: &only,
                        needed: &needed,
                        left_alone: left_alone.unwrap_or_default(),
                    }
                )
            );
        }
        None if end.succeeded => {
            println!();
            println!("{}", summary_line(counts, command, true));
        }
        None => {
            let closing = Closing {
                command,
                cluster: cluster_name,
                record: record.as_deref(),
                previous,
                ended: Ended::of(&result),
                current: end.current,
                on_error_continue: options.on_error == OnError::Continue,
                only: &only,
            };
            println!();
            println!("{}", observer::closing(counts, &closing));
        }
    }
    // Every run that did not succeed ends here, a fatal error included, so
    // the warning shows whichever way the run stopped after its prune.
    if json_log.is_none()
        && !end.succeeded
        && pruned_first
        && let Some(text) = observer::prune_first_failed(counts.pruned, cluster_name)
    {
        println!();
        println!("{text}");
    }
    if json_log.is_none()
        && let Some(text) = plan::render::left_behind_after_prune(&left)
    {
        println!();
        print!("{text}");
    }
    // The event stream already reports failed nodes and cancellation.
    if let Err(e) = &result
        && !matches!(
            e,
            scheduler::DeployError::NodesFailed { .. } | scheduler::DeployError::Cancelled { .. }
        )
    {
        eprintln!("{} {e}", output::red("error:"));
    }
    Ok(end)
}

/// What carries out a run: this command, or the Kix operator, which always
/// prunes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Runner {
    Cli,
    Operator,
}

/// Return the objects whose replace in the plan `p` deletes their data, or
/// whose data goes back to an older version, and that the person who runs
/// the command accepted with `--accept-migrations`. A command that hands the
/// deploy to the operator writes this list onto the Activation record,
/// because the operator plans again and asks no one. The operator then makes
/// neither change to an object outside the list.
pub(crate) fn accepted_replaces(
    p: &kix::plan::Planned,
) -> std::collections::BTreeSet<kix::manifest::types::ResourceId> {
    if p.checked.flags().accept_migrations {
        kix::cluster::migrate::objects_operator_stops_on(&p.migration_pairs)
    } else {
        Default::default()
    }
}

/// Report the stateful migrations the plan makes. Return false, after saying
/// why, when `command` must stop because `--accept-migrations` is not set.
/// `kix deploy` and `kix rollback` stop the same way.
pub(crate) fn migration_gate(p: &kix::plan::Planned, command: Command, runner: Runner) -> bool {
    let cluster = &p.build.graph().cluster_name;
    if !migrations_pass(&p.migration_pairs, &p.checked, cluster, command, runner) {
        return false;
    }
    if !p.migration_pairs.is_empty() {
        let pairs = plan::migrations::of_pairs(&p.migration_pairs);
        let prune = p.checked.flags().prune == PrunePolicy::Delete;
        output::progress_text(&format!("\n{}", plan::migrations::accepted(&pairs, prune)));
    }
    true
}

/// Return false, after saying why, when `migration_pairs`, the stateful
/// migrations of `checked`, include one that `--accept-migrations` must
/// accept and the flag is not set. Every plan a run carries out passes
/// here, including the plan a deploy made offline makes again once it
/// connects.
fn migrations_pass(
    migration_pairs: &[kix::cluster::migrate::MigrationPair],
    checked: &CheckedPlan,
    cluster: &str,
    command: Command,
    runner: Runner,
) -> bool {
    let accepted = if checked.flags().accept_migrations {
        kix::cluster::migrate::Accepted::Shown
    } else {
        kix::cluster::migrate::Accepted::Nothing
    };
    if kix::cluster::migrate::refused(migration_pairs, &accepted).is_empty() {
        return true;
    }
    let pairs = plan::migrations::of_pairs(migration_pairs);
    let fate = match runner {
        Runner::Operator => plan::migrations::SourceFate::OperatorPrunes,
        Runner::Cli if checked.flags().prune == PrunePolicy::Delete => {
            plan::migrations::SourceFate::Pruned
        }
        Runner::Cli => plan::migrations::SourceFate::Kept,
    };
    eprintln!();
    eprint!("{}", plan::migrations::stop(cluster, &pairs, fate, command));
    false
}

/// Say what to do about the writes the dry run says the cluster would refuse,
/// by the kind of refusal. `--on-error continue` is offered only when every
/// stop is a write the user fixes in the build, because it does not resolve
/// a conflict or bring a webhook back. It is not offered when a refused
/// write is a replace. Such a run leaves the old object in place and makes
/// the new record current, and Kix replaces an object only from the record
/// of the deploy that applied it.
pub(super) fn stop_advice(doc: &Plan, command: Command) -> Vec<String> {
    let refused_replace = doc
        .admission
        .items()
        .iter()
        .any(|r| doc.replaces.iter().any(|p| p.resource == r.resource));
    let conflicts = !doc.conflicts.items().is_empty();
    let unreachable = |r: &AdmissionRefusal| r.reason == RefusalReason::WebhookUnreachable;
    let webhooks = doc.admission.items().iter().any(unreachable);
    let others = doc.admission.items().iter().any(|r| !unreachable(r))
        || doc
            .prune
            .items()
            .iter()
            .any(|p| p.fate == kix::plan::document::PruneFate::DeleteRefused);
    let mut lines = Vec::new();
    if conflicts {
        lines.push(
            "For each field ownership conflict, take the fields with --force-conflicts, or set `ownership.cede` on the resource to leave them to the other manager.".to_string(),
        );
    }
    if webhooks {
        lines.push(
            "For each webhook Kix could not reach, get its backend running again, for example by scaling its Deployment back up.".to_string(),
        );
    }
    if others {
        lines.push(if conflicts || webhooks {
            "Fix the other refused writes.".to_string()
        } else {
            "Fix the refused writes.".to_string()
        });
    }
    let again = match command {
        Command::Deploy => "Then deploy again",
        Command::Rollback => "Then roll back again",
    };
    lines.push(
        if others && !conflicts && !webhooks && !refused_replace && command.takes_on_error() {
            format!("{again}, or rerun with --on-error continue to apply everything else.")
        } else {
            format!("{again}.")
        },
    );
    lines
}

pub(crate) fn parse_timeout(s: Option<&str>) -> Result<Duration> {
    let Some(s) = s else {
        return Ok(readiness::DEFAULT_TIMEOUT);
    };

    let s = s.trim();
    if s.is_empty() {
        return Ok(readiness::DEFAULT_TIMEOUT);
    }

    if let Some(minutes) = s.strip_suffix('m')
        && let Ok(m) = minutes.parse::<u64>()
    {
        return Ok(Duration::from_secs(m * 60));
    }
    if let Some(seconds) = s.strip_suffix('s')
        && let Ok(secs) = seconds.parse::<u64>()
    {
        return Ok(Duration::from_secs(secs));
    }
    if let Ok(secs) = s.parse::<u64>() {
        return Ok(Duration::from_secs(secs));
    }

    Err(miette!(
        "invalid timeout format '{s}'. Use '5m', '300s', or a number of seconds"
    ))
}

/// Force [`PrunePolicy::Delete`] for operator deploys so pre-flight checks
/// validate all orphan deletions that the operator will perform.
pub(super) fn operator_flags(flags: PlanFlags) -> PlanFlags {
    PlanFlags {
        prune: PrunePolicy::Delete,
        ..flags
    }
}

/// The id of the change record that made `kix deploy --operator` refuse the
/// flags the operator does not carry out.
const OPERATOR_FLAGS_ID: &str = "K7218";

/// Return the flags in `args` that the operator would not carry out. The CLI
/// sends the operator only the build, so it applies with its own fixed
/// readiness timeout, stops at the first failure, prunes, does not force
/// conflicts, and re-applies only what changed. The CLI prints the same
/// progress whatever `--log-format` and `--group-by` say. `--prune` asks for
/// what the operator does anyway, so it is not listed.
fn ignored_by_operator(args: &DeployArgs) -> Vec<&'static str> {
    [
        (args.timeout.is_some(), "--timeout"),
        (args.on_error == OnError::Continue, "--on-error continue"),
        (args.plan.reconcile, "--reconcile"),
        (args.plan.skip_orphan_check, "--skip-orphan-check"),
        (args.plan.prune_first, "--prune-first"),
        (args.plan.force_conflicts, "--force-conflicts"),
        (args.log_format != LogFormat::Pretty, "--log-format"),
        (args.group_by != GroupBy::Package, "--group-by"),
    ]
    .into_iter()
    .filter_map(|(given, flag)| given.then_some(flag))
    .collect()
}

/// Refuse `kix deploy --operator --only`: the operator deploys whole builds.
fn refuse_only_by_operator(args: &DeployArgs) -> Result<()> {
    if args.plan.only.is_empty() {
        return Ok(());
    }
    Err(miette!(
        "`kix deploy --operator` does not accept `--only`. Nothing was applied to the cluster. \
         The Kix operator always deploys the full build. Next: remove `--operator` to deploy \
         the selected instances from this machine, or remove `--only` to deploy the full build \
         with the operator."
    ))
}

/// Refuse `kix deploy --operator` with a flag the operator would not carry
/// out, naming every such flag given.
fn refuse_ignored_by_operator(args: &DeployArgs) -> Result<()> {
    let flags = ignored_by_operator(args);
    if flags.is_empty() {
        return Ok(());
    }
    let list = flags
        .iter()
        .map(|f| format!("`{f}`"))
        .collect::<Vec<_>>()
        .join(", ");
    Err(miette!(
        "[{OPERATOR_FLAGS_ID}] `kix deploy --operator` does not accept {list}. Nothing was applied to the cluster. The Kix operator runs with fixed settings: it fails any resource that goes 300 seconds without readiness progress, stops at the first failure, deletes orphaned resources, never takes over fields owned by another field manager, and skips unchanged resources. Progress output in operator mode is also fixed. Remove any unsupported flags to deploy with the operator, or remove `--operator` to deploy from this machine."
    ))
}

fn run_operator(args: &DeployArgs, ctx: &mut CommandContext) -> Result<Exit> {
    // Run the same plan and pre-flight checks as a direct deploy so invalid
    // builds are rejected before the Activation is submitted to the cluster.
    let Some(mut p) = prepare(&args.plan, operator_flags(flags_of(&args.plan)), None, ctx)? else {
        return Ok(Exit::Success);
    };
    // No dry run: the document judges the data of what the operator's
    // prune deletes, for the section that leads the plan.
    let doc = document(&mut p, None, false);
    // The build came from this Kix, so a withdrawn one must not hand it to
    // the operator either.
    let withdrawn_kix = withdrawn::check(&args.plan.cluster, stops::Writer::Deploy)?;
    let checked = &p.checked;
    let activation_name = checked
        .activation_name()
        .map(str::to_string)
        .ok_or_else(|| miette!("no Activation resource found in cluster manifests"))?;
    if output::shows_prompt_subject(args.yes) {
        output::progress_text(&crate::plan::render::render_data_loss(&doc));
        plan::print_checked(
            checked,
            "to be deleted after the apply (the operator always prunes)",
            ctx.global.verbose > 0,
        );
        plan::print_shared(checked.shared_orphans());
    }
    // Enforce `--accept-migrations` on the CLI before delegating to the
    // non-interactive operator.
    if !migration_gate(&p, Command::Deploy, Runner::Operator) {
        return Ok(Exit::Failure);
    }
    let accepted_replaces = accepted_replaces(&p);
    let cluster = p.build.graph().cluster_name.clone();
    // A plan made from the local cache (`--offline`) did not
    // connect, so the target checks run once the command connects below.
    let target_checks = p
        .connected
        .is_none()
        .then(|| p.checked.target_checks().clone());
    let activation_identity_hash = p.checked.activation_identity_hash().map(str::to_string);
    let kubernetes_uid = p.build.graph().kubernetes_uid.clone();
    let build = p.build;
    let result_path = build.graph().built_via.clone();

    // Compute provenance on the CLI because the operator has no access to the
    // source repository.
    let receipt = ctx.receipts.of_build(&build, &ctx.global.flake);
    print_warnings(&ctx.receipts.warnings(&receipt));

    if !args.yes {
        if !output::is_interactive() {
            return Err(output::refuse_unconfirmed(
                output::Unconfirmed::Deploy,
                &cluster,
            ));
        }
        print!("\nDelegate deploy to operator? [y/N] ");
        std::io::Write::flush(&mut std::io::stdout()).into_diagnostic()?;
        let mut input = String::new();
        std::io::stdin().read_line(&mut input).into_diagnostic()?;
        let input = input.trim().to_lowercase();
        if input != "y" && input != "yes" {
            println!("Deploy cancelled.");
            return Ok(Exit::Success);
        }
    }

    let source_path = result_path.display().to_string();
    let session = ctx.session();

    let reconciled = ctx.runtime()?.block_on(async {
        let (client, records, connection) =
            super::operator::connect_and_verify(&session).await?;
        super::operator::require_features(&client).await?;
        if let Some(checks) = &target_checks {
            checks
                .run(&client, &connection, &|event| plan::progress::print(event))
                .await
                .map_err(|e| miette!("{e}"))?;
        }

        crate::say!(
            "Applying Activation CR '{}' (source: {})...",
            output::bold(&activation_name),
            output::dim(&source_path),
        );

        let request = super::operator::apply_activation(
            &records,
            &activation_name,
            &cluster,
            &source_path,
            activation_identity_hash.as_deref(),
            kubernetes_uid.as_deref(),
            build.graph().record(),
            Some(&receipt),
            &accepted_replaces,
        )
        .await?;
        // The operator may already be deploying, so a failed note warns
        // instead of stopping the command.
        if let Some(version) = &withdrawn_kix
            && let Err(e) = records.note_withdrawn_kix(&activation_name, version).await
        {
            eprintln!(
                "warning: could not set {} on Activation '{activation_name}' for Kix {}: {e}. The deploy continues without that annotation.",
                kix::manifest::keys::WITHDRAWN_KIX,
                version.release()
            );
        }

        crate::say!(
            "  {} Activation CR applied. Waiting for operator...",
            output::green("✓"),
        );

        let reconciled =
            super::operator::watch_activation_progress(&records, &activation_name, &request)
                .await?;

        let (ending, phase) = match reconciled {
            Reconciled::Active => (output::green("complete"), output::green("Active")),
            Reconciled::Degraded => (output::red("failed"), output::yellow("Degraded")),
        };
        println!();
        println!(
            "Deploy via operator {ending}: Activation '{}' is {phase}",
            output::bold(&activation_name),
        );

        Ok::<_, miette::Report>(reconciled)
    })?;

    // Save the activation path for the next deploy's diff; both `Active` and
    // `Degraded` records are current.
    if let Err(e) = kix::eval::store::save_activation_path(&cluster, &result_path) {
        tracing::warn!(
            "could not save the local build path; later commands may be unable to find this deployment: {e}"
        );
    }

    Ok(Exit::failure_if(reconciled == Reconciled::Degraded))
}
