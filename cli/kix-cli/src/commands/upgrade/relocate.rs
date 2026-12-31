//! Move one cluster to another input: `kix upgrade <cluster> --to <input>`.
//!
//! The move is an upgrade of that one cluster. Kix builds it with the
//! version it is on, lists it under the other input in `[versions]`, builds
//! it again, and reports what changed, as an upgrade of an input does.

use std::path::Path;

use kix::release::{self, Source};
use kix::version::Version;
use miette::miette;

use super::choose::{Chosen, check_acknowledged};
use super::halt::{Flow, refused};
use super::preview::dry_run;
use super::report::{UpgradeReport, UpgradeResult};
use super::route::plan_route;
use super::run::{Run, work_dir};
use super::state::UpgradeState;
use super::subject::{Subject, release_of};
use super::target::Decision;
use crate::cli::UpgradeArgs;
use crate::exit::Exit;

/// Move the cluster that `subject` names to its new input.
pub(super) fn relocate(
    dir: &Path,
    subject: Subject,
    args: &UpgradeArgs,
    previous: Option<&UpgradeState>,
    verbose: bool,
    report: &mut UpgradeReport,
) -> Flow<Exit> {
    let Subject::Cluster { cluster, from, to } = &subject else {
        unreachable!("only a cluster is moved between inputs");
    };
    let resume = previous.filter(|s| s.unfinished());
    if from == to && resume.is_none() {
        tell!("Cluster `{cluster}` already uses input `{to}`. Nothing to move.");
        return Ok(Exit::Success);
    }
    let to_version = release_of(dir, to)?;
    // A stopped run already changed [versions], so the version the cluster
    // came from is the one the run recorded.
    let from_version = match resume {
        Some(s) => Some(s.from.parse::<Version>().map_err(|_| {
            miette!(
                "Cannot resume from kix-upgrade.json: `from` (`{}`) is not a valid Kix version. No project files were modified. Delete kix-upgrade.json to discard the saved upgrade state, then run `{}` again.",
                s.from,
                subject.command()
            )
        })?),
        None => release_of(dir, from)?,
    };
    report.versions(from_version.as_ref(), to_version.as_ref());
    let (Some(from_version), Some(to_version)) = (&from_version, &to_version) else {
        let why = match (&from_version, &to_version) {
            (None, None) => format!(
                "Inputs `{from}` and `{to}` do not pin Kix versions in flake.lock, so Kix cannot compare builds."
            ),
            (None, Some(_)) => format!(
                "Input `{from}` does not pin a Kix version in flake.lock, so Kix cannot compare builds."
            ),
            (Some(_), None) => format!(
                "Input `{to}` does not pin a Kix version in flake.lock, so Kix cannot compare builds."
            ),
            (Some(_), Some(_)) => unreachable!(),
        };
        return edit_only(dir, &subject, args.dry_run, &why, report);
    };
    let (from_version, to_version) = (from_version.clone(), to_version.clone());
    if to_version < from_version {
        return Err(refused(format!(
            "Cannot move cluster `{cluster}` to input `{to}`: `{to}` pins Kix {to_rel}, which is older than `{cluster}`'s current Kix {from_rel} (on input `{from}`). `kix upgrade` only moves clusters to a newer version of Kix.\nNo project files were modified.\nNext: to go back to Kix {to_rel}, move `\"{cluster}\"` from `{from}` to `{to}` in kix.toml [versions] yourself. If Kix {from_rel} has already deployed `{cluster}`, first read how to go back: {guide}",
            to_rel = to_version.release(),
            from_rel = from_version.release(),
            guide = kix::versions::go_back_guide()
        )));
    }
    if to_version == from_version {
        return edit_only(
            dir,
            &subject,
            args.dry_run,
            &format!(
                "Inputs `{from}` and `{to}` both pin Kix {}, so the cluster's version of Kix does not change.",
                to_version.release()
            ),
            report,
        );
    }
    let decision = Decision::Proceed {
        from: from_version.clone(),
        target: to_version.clone(),
        requested: to_version.release(),
    };
    if resume.is_none() && !args.dry_run {
        check_acknowledged(previous, &decision, &subject.command())?;
    }
    let source = Source::from_env();
    let index = release::fetch_index(&source).map_err(|e| miette!("{e}"))?;
    let chosen = Chosen {
        decision,
        pinned: Some(from_version.clone()),
        index: Some(index),
        source,
        system: release::system().map_err(|e| miette!("{e}"))?,
        min_age: None,
        today: chrono::Utc::now().date_naive(),
    };
    let mut route = plan_route(
        &chosen,
        from_version.clone(),
        to_version.clone(),
        to_version.release(),
    )?;
    report.route(&route);
    if let Some((stop, _)) = &route.stop {
        return Err(refused(format!(
            "Cannot move cluster `{cluster}` directly from Kix {} (input `{from}`) to Kix {} (input `{to}`): Kix {stop} must be deployed to `{cluster}` first.\nNo project files were modified.\nNext: run `kix upgrade {from} --to {stop}`, deploy `{cluster}` with `kix deploy {cluster}`, then run `{}` again.",
            from_version.release(),
            to_version.release(),
            subject.command(),
            stop = stop.release()
        )));
    }
    // The cluster goes straight to the version its new input pins. No input
    // pins a version between the two.
    route.steps = vec![route.goal.clone()];
    if args.dry_run {
        dry_run(&subject, &route, args, verbose, report);
        return Ok(Exit::Success);
    }
    let mut run = Run {
        work: work_dir(dir, &subject),
        dir: dir.to_path_buf(),
        source: chosen.source,
        installed_here: Vec::new(),
        from: from_version.clone(),
        pinned: if from == to { to_version } else { from_version },
        state: None,
        pin_files_before: Vec::new(),
        verbose,
        subject,
        report,
    };
    run.baseline(resume, &route)?;
    run.begin(resume, &route)?;
    if let Err((failing, failures)) = run.walk(&route)? {
        return Err(run.stopped_at(&route, &failing, &failures));
    }
    run.finish(&route)
}

/// List the cluster under its new input without building, and say `why`
/// there is nothing to compare. With `dry_run`, change nothing.
fn edit_only(
    dir: &Path,
    subject: &Subject,
    dry_run: bool,
    why: &str,
    report: &mut UpgradeReport,
) -> Flow<Exit> {
    let Subject::Cluster { cluster, to, .. } = subject else {
        unreachable!("only a cluster is moved between inputs");
    };
    if dry_run {
        tell!(
            "`{}` would move cluster `{cluster}` to input `{to}` in kix.toml (dry run, no files changed). {why}",
            subject.command()
        );
        report.result = UpgradeResult::DryRun;
        return Ok(Exit::Success);
    }
    kix::versions::move_cluster(dir, cluster, to).map_err(|e| refused(e.to_string()))?;
    report.result = UpgradeResult::NotCompared;
    tell!("Moved cluster `{cluster}` to input `{to}` (updated kix.toml). {why}");
    tell!("Commit kix.toml, and run `kix plan {cluster}` before deploying to preview any changes.");
    Ok(Exit::Success)
}
