//! Print what an upgrade would do, for `kix upgrade --dry-run`.

use kix::changes::Kind;
use kix::installs;
use kix::version::Version;

use super::out;
use super::plan::{self, Applying};
use super::route::Route;
use super::subject::Subject;
use crate::cli::UpgradeArgs;

/// Print what the upgrade of `subject` along `route` would do, changing
/// nothing. A dry run builds nothing, so it does not know which packages the
/// clusters install, and every record counts.
pub(super) fn dry_run(subject: &Subject, route: &Route, args: &UpgradeArgs, verbose: bool) {
    let from = &route.from;
    let applying = plan::applying(&route.records, from, &route.goal, None, &route.shipped);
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
    println!("Kix {from} -> {target} (dry run, no files changed)");
    if let Some((stop, until)) = p.stop {
        println!();
        println!(
            "Kix {} must be deployed to every cluster before upgrading further, so this upgrade will stop at Kix {} on the way to {target}.",
            stop.release(),
            until.release()
        );
    }
    if !p.without_notes.is_empty() {
        println!();
        for line in out::without_notes_paragraph(p.without_notes) {
            println!("{line}");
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
        println!();
        println!("{changes} between {from} and {target}:");
        println!(
            "  (`kix upgrade` learns which packages your clusters use when it builds them, so no note is marked here)"
        );
        println!();
    } else if p.without_notes.is_empty() {
        println!();
        println!("No breaking, security, or upgrade notes between {from} and {target}.");
    }
    if !notes.is_empty() {
        if listed == 0 {
            println!();
        }
        for line in notes {
            println!("{line}");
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
        println!();
        match to_install {
            0 => println!("Stepping plan if direct jump fails: {versions} (all installed)."),
            1 => println!(
                "Stepping plan if direct jump fails: {versions} (1 version would be installed)."
            ),
            n => println!(
                "Stepping plan if direct jump fails: {versions} ({n} versions would be installed)."
            ),
        }
    }
    let config: Vec<String> = p
        .applying
        .iter()
        .filter(|a| a.record.kind == Kind::Error)
        .map(Applying::reference)
        .collect();
    println!();
    match config.as_slice() {
        [] => {}
        [one] => println!(
            "`kix upgrade` will stop at the step for [{one}] until you make the config change above."
        ),
        many => println!(
            "`kix upgrade` will stop for [{}] until you make the config changes above.",
            many.join("], [")
        ),
    }
    println!("Next: run `{}`.", p.command);
}
