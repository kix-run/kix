//! Compare the builds once every step built, and report what a person
//! should review.

use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};

use kix::changes::Kind;
use kix::version::Version;
use miette::{Result, miette};

use super::EXIT_NEEDS_PERSON;
use super::halt::Flow;
use super::phases::packages_in_use;
use super::plan::{self, Applying};
use super::report::UpgradeResult;
use super::route::Route;
use super::run::Run;
use super::state::UpgradeState;
use super::subject::Subject;
use super::{compare, out, search};
use crate::exit::Exit;
use kix::flake_lock::INPUT;

impl Run<'_> {
    /// Compare the builds, print the release notes and what a person should
    /// review, forget the run's state, and return how the run ends.
    pub(super) fn finish(&mut self, route: &Route) -> Flow<Exit> {
        let (from, goal) = (&route.from, &route.goal);
        // Both ends built every cluster, so the packages in use are known
        // from here on. A package whose id changed within the range is in
        // the union under each id.
        let in_use = packages_in_use(&[self.work.join("before"), self.work.join(goal.release())]);
        let applying = &plan::applying(&route.records, from, goal, in_use.as_ref(), &route.shipped);
        self.report.notes(applying);
        let report = report_changes(
            &self.work.join("before"),
            &self.work.join(goal.release()),
            from,
            goal,
        )?;

        let notes = out::notes(applying, false, from, goal);
        if !notes.is_empty() {
            tell!();
            tell!("Release notes for this upgrade:");
            if let Some(legend) = out::legend(applying) {
                tell!("{legend}");
            }
            for line in notes {
                tell!("{line}");
            }
        }
        print_cli_hits(&self.dir, applying);
        self.prune(from, goal);

        let mut items = report.review.items();
        for a in silent(applying) {
            items.push(if a.record.touches_data {
                out::data_item(a)
            } else {
                out::silent_item(a)
            });
        }
        let result = finished(Findings {
            stop: route.stop.is_some(),
            changed: report.any_changed,
            silent: silent(applying).next().is_some(),
        });
        self.report.result = result;
        UpgradeState::forget(&self.dir)?;

        tell!();
        let upgraded = match &self.subject {
            Subject::Input { name, .. } if name == INPUT => {
                format!("Upgraded to Kix {}", goal.release())
            }
            Subject::Input { name, .. } => {
                format!("Upgraded input `{name}` to Kix {}", goal.release())
            }
            Subject::Cluster { cluster, to, .. } => format!(
                "Moved cluster `{cluster}` to Kix {} (input `{to}`)",
                goal.release()
            ),
        };
        if result == UpgradeResult::Upgraded {
            tell!("{upgraded}. Ready to deploy.");
            return Ok(Exit::Success);
        }
        if let Some((r, _)) = &route.stop {
            items.push(vec![
                format!(
                    "Kix {} must be deployed to all clusters before continuing to {}",
                    r.release(),
                    route.target.release()
                ),
                format!(
                    "     (`kix deploy` on {} will refuse any cluster still on {}).",
                    route.target.release(),
                    from.release()
                ),
                format!(
                    "     flake.nix and flake.lock are pinned to {}.",
                    goal.release()
                ),
            ]);
        }
        tell!("{upgraded}, but review before deploying:");
        for line in out::numbered(&items) {
            tell!("{line}");
        }
        if route.stop.is_some() {
            tell!(
                "Next: commit this {} step and deploy every cluster with `kix deploy <cluster>`, then run `{}` to continue to {}.",
                goal.release(),
                self.subject.command(),
                route.target.release()
            );
        }
        Ok(EXIT_NEEDS_PERSON)
    }
}

/// What an upgrade that built every step found.
#[derive(Debug, Clone, Copy, Default)]
struct Findings {
    /// A required stop ended the upgrade before the target.
    stop: bool,
    /// An object changed in some cluster.
    changed: bool,
    /// A record changes behaviour or data with no error.
    silent: bool,
}

/// Return how an upgrade that built every step ends.
fn finished(f: Findings) -> UpgradeResult {
    if f.stop {
        UpgradeResult::RequiredStop
    } else if f.changed || f.silent {
        UpgradeResult::NeedsReview
    } else {
        UpgradeResult::Upgraded
    }
}

/// What the comparison of the builds found.
struct Report {
    any_changed: bool,
    review: out::Review,
}

/// Compare the builds in `before` and `after`, print what changed, grouped
/// by clusters that changed the same way, and return what the review list
/// needs.
fn report_changes(before: &Path, after: &Path, from: &Version, to: &Version) -> Result<Report> {
    let names = |d: &Path| -> BTreeSet<String> {
        std::fs::read_dir(d)
            .into_iter()
            .flatten()
            .flatten()
            .filter(|e| e.path().is_dir())
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect()
    };
    let clusters: BTreeSet<String> = names(before).union(&names(after)).cloned().collect();
    let load = |d: PathBuf| -> Result<BTreeMap<String, compare::Object>> {
        if d.is_dir() {
            compare::load_dir(&d).map_err(|e| miette!("{e}"))
        } else {
            Ok(BTreeMap::new())
        }
    };
    let mut groups: BTreeMap<Vec<String>, Vec<String>> = BTreeMap::new();
    let mut report = Report {
        any_changed: false,
        review: out::Review::default(),
    };
    for cluster in &clusters {
        let changes = compare::compare(&load(before.join(cluster))?, &load(after.join(cluster))?);
        report.any_changed |= !changes.is_empty();
        report.review.add(cluster, &changes);
        groups
            .entry(out::change_lines(&changes))
            .or_default()
            .push(cluster.clone());
    }
    tell!();
    tell!("Manifest changes ({} -> {}):", from.release(), to.release());
    let (same, changed): (Vec<_>, Vec<_>) = groups.iter().partition(|(lines, _)| lines.is_empty());
    for (_, clusters) in same {
        tell!("  {}: no objects changed", out::list(clusters));
    }
    for (lines, clusters) in changed {
        tell!("  {}:", out::list(clusters));
        for line in lines {
            tell!("    {line}");
        }
    }
    Ok(report)
}

/// Return the applying records that change behaviour with no error and
/// [can change the project's clusters](super::plan::touches_project).
fn silent(applying: &[Applying]) -> impl Iterator<Item = &Applying> {
    applying
        .iter()
        .filter(|a| a.record.kind == Kind::Silent && a.touches_project)
}

/// Search the project's scripts and CI files in `dir` for uses of the commands and
/// flags the `applying` records change, and print what matched.
fn print_cli_hits(dir: &Path, applying: &[Applying]) {
    let cli = crate::cli::command();
    let mut needles: Vec<search::Needle> = applying
        .iter()
        .flat_map(|a| a.record.cli.iter().map(|c| (c, a.record.kind)))
        .filter_map(|(entry, kind)| search::needle(entry, kind, &cli))
        .collect();
    needles.sort_by(|a, b| a.entry.cmp(&b.entry));
    needles.dedup();
    if needles.is_empty() {
        return;
    }
    let Some(files) = search::tracked(dir) else {
        tell!();
        tell!(
            "Note: skipped searching project files for changed commands or flags (not a git repository)."
        );
        return;
    };
    let hits = search::search(dir, &files, &needles);
    if !hits.is_empty() {
        tell!();
        tell!("Project files matching changed commands or flags:");
        for hit in &hits {
            tell!("  {}:{}: {}", hit.file, hit.line, hit.text);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_finished_upgrade_needs_a_person_for_any_finding() {
        let none = Findings::default();
        assert_eq!(finished(none), UpgradeResult::Upgraded);
        for f in [
            Findings {
                changed: true,
                ..none
            },
            Findings {
                silent: true,
                ..none
            },
        ] {
            assert_eq!(finished(f), UpgradeResult::NeedsReview, "{f:?}");
        }
        let stop = Findings {
            stop: true,
            changed: true,
            ..none
        };
        assert_eq!(finished(stop), UpgradeResult::RequiredStop);
    }
}
