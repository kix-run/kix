//! Print what an upgrade would do, for `kix upgrade --dry-run`.

use kix::changes::Kind;
use kix::installs;
use kix::version::Version;

use super::out;
use super::plan::{self, Applying};
use super::report::{UpgradeReport, UpgradeResult};
use super::route::Route;
use super::subject::Subject;
use crate::cli::UpgradeArgs;

/// Print what the upgrade of `subject` along `route` would do, changing
/// nothing. A dry run builds nothing, so it does not know which packages the
/// clusters install. It lists every record and marks none.
pub(super) fn dry_run(
    subject: &Subject,
    route: &Route,
    args: &UpgradeArgs,
    verbose: bool,
    report: &mut UpgradeReport,
) {
    let from = &route.from;
    let applying = plan::applying(&route.records, from, &route.goal, None, &route.shipped);
    report.result = UpgradeResult::DryRun;
    preview(&Preview {
        from,
        target: &route.target,
        steps: &route.steps,
        stop: route.stop.as_ref(),
        applying: &applying,
        without_notes: &route.without_notes,
        verbose,
        command: &match (subject, args.to.as_deref()) {
            (Subject::Cluster { .. }, _) | (_, None | Some("latest")) => subject.command(),
            (_, Some(text)) => format!("{} --to {text}", subject.command()),
        },
    });
}

struct Preview<'a> {
    from: &'a Version,
    target: &'a Version,
    steps: &'a [Version],
    stop: Option<&'a (Version, Version)>,
    applying: &'a [Applying],
    without_notes: &'a [String],
    verbose: bool,
    /// The command that runs this upgrade, as the person typed it without
    /// `--dry-run`.
    command: &'a str,
}

fn preview(p: &Preview) {
    let (from, target) = (p.from.release(), p.target.release());
    tell!("Kix {from} -> {target} (dry run, no files changed)");
    if let Some((stop, until)) = p.stop {
        tell!();
        tell!(
            "Kix {} must be deployed to every cluster before upgrading further, so this upgrade will stop at Kix {} on the way to {target}.",
            stop.release(),
            until.release()
        );
    }
    if !p.without_notes.is_empty() {
        tell!();
        for line in out::without_notes_paragraph(p.without_notes) {
            tell!("{line}");
        }
    }
    let listed = out::listed(p.applying).len();
    let notes = out::notes(p.applying, true, p.from, p.target);
    if listed > 0 {
        let changes = if listed == 1 {
            "1 change".to_string()
        } else {
            format!("{listed} changes")
        };
        tell!();
        tell!("{changes} between {from} and {target}:");
        tell!(
            "  (`--dry-run` does not build clusters; `kix upgrade` marks notes for packages you use with `*`)"
        );
        tell!();
    } else if p.without_notes.is_empty() {
        tell!();
        tell!("No breaking, security, or upgrade notes between {from} and {target}.");
    }
    if !notes.is_empty() {
        if listed == 0 {
            tell!();
        }
        for line in notes {
            tell!("{line}");
        }
    }
    if p.verbose {
        let to_install = p
            .steps
            .iter()
            .filter(|v| !installs::installed().iter().any(|i| &i.version == *v))
            .count();
        let versions: Vec<String> = p.steps.iter().map(Version::release).collect();
        let versions = out::list(&versions);
        tell!();
        match to_install {
            0 => tell!("Stepping plan if direct jump fails: {versions} (all installed)."),
            1 => tell!(
                "Stepping plan if direct jump fails: {versions} (1 version would be installed)."
            ),
            n => tell!(
                "Stepping plan if direct jump fails: {versions} ({n} versions would be installed)."
            ),
        }
    }
    // A dry run does not know which packages or library functions the
    // project uses, so it cannot tell which of these records stop the build.
    let config: Vec<String> = p
        .applying
        .iter()
        .filter(|a| a.record.kind == Kind::Error && plan::can_fail_build(&a.record))
        .map(Applying::reference)
        .collect();
    tell!();
    match config.as_slice() {
        [] => {}
        [one] => tell!(
            "If [{one}] affects your clusters, `kix upgrade` will stop at the failing release so you can update your config."
        ),
        many => tell!(
            "If any config change above ([{}]) affects your clusters, `kix upgrade` will stop at each failing release so you can update your config.",
            many.join("], [")
        ),
    }
    tell!("Next: run `{}`.", p.command);
}
