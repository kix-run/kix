//! `kix upgrade`: move a project to a newer version of Kix.
//!
//! The Kix that runs this command never evaluates the project. Every list
//! and build runs as a subprocess of the installed Kix that matches the
//! project at that step, handed over as `select` does. From another version
//! it reads only the cluster list and an exported manifest directory.

/// Print a line of the run for a person: to stdout, or to stderr when stdout
/// carries the [`UpgradeReport`]. Unlike [`say!`](crate::say), `-q` does not
/// hide it.
macro_rules! tell {
    () => {
        crate::output::progress_text("\n")
    };
    ($($arg:tt)*) => {
        crate::output::progress_text(&format!("{}\n", format_args!($($arg)*)))
    };
}

mod acknowledge;
mod choose;
mod compare;
mod finish;
mod halt;
mod out;
mod phases;
mod pin;
mod pins;
mod plan;
mod preview;
mod relocate;
mod report;
mod route;
mod run;
mod search;
pub mod state;
mod subject;
mod subprocess;
mod target;

use miette::{Result, miette};

use crate::cli::{GlobalArgs, UpgradeArgs};
use crate::exit::Exit;
use crate::output;
use acknowledge::acknowledge;
pub use acknowledge::{Unacknowledged, check_deploy};
use choose::{NothingToCompare, check_acknowledged, choose, conclude, pin_only, reset_moved_tag};
use halt::{Flow, Halt, refused};
use kix::flake_lock::INPUT;
use kix::version::Version;
use preview::dry_run;
use relocate::relocate;
pub use report::UpgradeReport;
use route::plan_route;
use run::{Run, work_dir};
use state::UpgradeState;
use subject::Subject;
use target::Decision;

/// A build failed.
const EXIT_BUILD_FAILED: Exit = Exit::UpgradeBuildFailed;
/// The upgrade finished, and a person should read what changed.
const EXIT_NEEDS_PERSON: Exit = Exit::UpgradeNeedsPerson;

pub fn run(args: &UpgradeArgs, global: &GlobalArgs) -> Result<Exit> {
    let mut report = UpgradeReport::new();
    let end = upgrade(args, global, &mut report);
    report.ended(&end);
    let exit = end.or_else(Halt::end);
    output::result(&report)?;
    exit
}

/// Run `kix upgrade`: work out what the command moves, then move an input
/// to a newer release ([`upgrade_input`]) or a cluster to another input
/// ([`relocate`]).
fn upgrade(args: &UpgradeArgs, global: &GlobalArgs, report: &mut UpgradeReport) -> Flow<Exit> {
    let verbose = global.verbose > 0;
    let Some(dir) = super::project_dir(&global.flake).filter(|d| d.is_dir()) else {
        return Err(refused(format!(
            "Cannot run `kix upgrade` on non-local flake `{}`: `kix upgrade` must edit flake.nix and flake.lock in a local directory.\nNext: clone the project locally and run `kix upgrade` from that directory.",
            global.flake
        )));
    };
    if !args.acknowledge.is_empty() {
        acknowledge(&dir, &args.acknowledge)?;
        return Ok(Exit::Success);
    }
    let subject = Subject::resolve(&dir, args)?;
    report.subject(&subject);
    let config = kix::project::ProjectConfig::read(Some(&dir), None).map_err(|e| miette!("{e}"))?;
    let previous = UpgradeState::read(&dir).map_err(|e| miette!("{e}"))?;
    if let Some(unfinished) = previous
        .as_ref()
        .filter(|s| s.unfinished() && !subject.wrote(s))
    {
        let other = subject::command_of(unfinished);
        return Err(refused(format!(
            "Cannot run `{}`: an earlier `{other}` run to Kix {} has not finished (recorded in kix-upgrade.json).\nNo project files were modified.\nNext: run `{other}` to finish that upgrade, or delete kix-upgrade.json to discard its saved state.",
            subject.command(),
            unfinished.to,
        )));
    }
    match &subject {
        Subject::Input { .. } => upgrade_input(
            dir,
            subject,
            args,
            config.upgrade_min_age,
            previous.as_ref(),
            verbose,
            report,
        ),
        Subject::Cluster { .. } => {
            relocate(&dir, subject, args, previous.as_ref(), verbose, report)
        }
    }
}

/// Move an input to a newer release. Each step owns one job: [`choose`]
/// decides the target, [`conclude`] ends a run that does not proceed,
/// [`plan_route`] works out the steps, [`Run::baseline`] builds the
/// clusters as they are, [`Run::walk`] pins and builds each step, and
/// [`Run::finish`] reports what changed.
fn upgrade_input(
    dir: std::path::PathBuf,
    subject: Subject,
    args: &UpgradeArgs,
    min_age: Option<u32>,
    previous: Option<&UpgradeState>,
    verbose: bool,
    report: &mut UpgradeReport,
) -> Flow<Exit> {
    let Subject::Input { name, clusters } = subject.clone() else {
        unreachable!("only an input moves to a newer release");
    };
    let resume = previous.filter(|s| s.unfinished());
    let command = subject.command();
    // The first lock of an input keeps the tag flake.nix names. After that,
    // an input moves to the version `kix` is on. `--to` overrides both.
    let written = match (&args.to, name.as_str()) {
        (None, input) if input != INPUT && resume.is_none() => {
            pin::first_lock(&dir, input).map_err(|e| refused(e.to_string()))?
        }
        _ => None,
    };
    let to = match (&args.to, name.as_str()) {
        (Some(to), _) => Some(to.clone()),
        (None, INPUT) => None,
        (None, _) if resume.is_some() => None,
        (None, _) if written.is_some() => written.as_ref().map(Version::release),
        (None, _) => Some(version_of_kix(&dir, &name, &command)?),
    };
    let chosen = choose(&dir, &name, to.as_deref(), min_age, resume)?;
    report.versions(chosen.pinned.as_ref(), None);
    if resume.is_none() && !args.dry_run {
        check_acknowledged(previous, &chosen.decision, &subject.command())?;
    }
    let Decision::Proceed {
        from,
        target,
        requested,
    } = chosen.decision.clone()
    else {
        return conclude(&dir, &name, &command, chosen, args.dry_run, report);
    };
    report.versions(Some(&from), Some(&target));
    // The upgrade builds the baseline with the version the lock pins, so a
    // tag a person moved in flake.nix goes back to it first.
    if resume.is_none() && !args.dry_run {
        reset_moved_tag(&dir, &name)?;
    }
    if clusters.as_ref().is_some_and(Vec::is_empty) {
        pin_only(
            &dir,
            &name,
            &command,
            &target,
            args.dry_run,
            NothingToCompare::NoClusters,
            report,
        )?;
        return Ok(Exit::Success);
    }
    let route = plan_route(&chosen, from, target, requested)?;
    report.route(&route);
    if args.dry_run {
        dry_run(&subject, &route, args, verbose, report);
        return Ok(Exit::Success);
    }

    let mut run = Run {
        work: work_dir(&dir, &subject),
        subject,
        dir,
        source: chosen.source,
        installed_here: Vec::new(),
        from: route.from.clone(),
        pinned: chosen.pinned.unwrap_or_else(|| route.from.clone()),
        state: None,
        pin_files_before: Vec::new(),
        verbose,
        report,
    };
    run.baseline(resume, &route)?;
    run.begin(resume, &route)?;
    if let Err((failing, failures)) = run.walk(&route)? {
        return Err(run.stopped_at(&route, &failing, &failures));
    }
    run.finish(&route)
}

/// Return the version the input `kix` pins, which `command` moves the input
/// `name` to when it names no version. Refuse when there is none, or when
/// `name` already pins a newer one, such as a nightly build.
fn version_of_kix(dir: &std::path::Path, name: &str, command: &str) -> Flow<String> {
    let kix = subject::release_of(dir, INPUT)?;
    let own = subject::release_of(dir, name).ok().flatten();
    let why = match (&kix, &own) {
        (None, _) => format!(
            "`{command}` upgrades `{name}` to match input `kix`, which pins no version of Kix in flake.lock."
        ),
        (Some(kix), Some(own)) if own > kix => format!(
            "`{name}` pins Kix {}, which is newer than Kix {} on input `kix`.",
            own.release(),
            kix.release()
        ),
        (Some(kix), _) => return Ok(kix.release()),
    };
    Err(refused(format!(
        "Cannot upgrade input `{name}` without `--to`: {why}\nNo project files were modified.\nNext: pass a version with `{command} --to <version>`."
    )))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_refusal_prints_and_ends_with_failure() {
        assert_eq!(refused("No.").end().unwrap(), Exit::Failure);
        assert_eq!(
            Halt::Stopped(EXIT_NEEDS_PERSON).end().unwrap(),
            EXIT_NEEDS_PERSON
        );
        assert!(Halt::from(miette!("broken")).end().is_err());
    }
}
