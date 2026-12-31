//! The phases of a run that build: the baseline, the steps, and the stop at
//! a step that failed.

use std::collections::BTreeSet;
use std::path::PathBuf;

use kix::changes::Kind;
use kix::version::Version;
use miette::miette;

use super::EXIT_BUILD_FAILED;
use super::compare;
use super::finish::{by_kind, data_changes};
use super::halt::{Flow, Halt, refused};
use super::out::{self, Failed};
use super::plan::{self, Applying};
use super::route::{Route, Walk, stopped_lines, walk_from};
use super::run::{Failures, Outcome, Run};
use super::state::{self, Status, UpgradeState};
use super::subject::Subject;

/// The phases of a run, in the order [`super::upgrade`] calls them.
impl Run<'_> {
    /// Build the project as it is, with the version the upgrade starts from.
    /// A resumed run reuses the builds the stopped run cached instead,
    /// because after the first pin the version it started from can no
    /// longer evaluate the project.
    pub(super) fn baseline(&mut self, resume: Option<&UpgradeState>, route: &Route) -> Flow<()> {
        let (from, goal) = (&route.from, &route.goal);
        let before = self.work.join("before");
        if let Some(s) = resume {
            if s.before != before || !before.is_dir() {
                return Err(refused(format!(
                    "Cannot resume upgrade from Kix {from}: cached baseline builds were not found at {}.\nflake.nix and flake.lock remain at Kix {pinned}.\nNext: delete kix-upgrade.json and run `{command}` to start a new comparison from Kix {pinned}.",
                    before.display(),
                    command = self.subject.command(),
                    from = from.release(),
                    pinned = self.pinned.release()
                )));
            }
            // Name the pin only when the project is on a step between the
            // two ends; otherwise the next lines say what Kix does first.
            if &self.pinned != from && &self.pinned != goal {
                tell!(
                    "Resuming upgrade Kix {} -> {} (from {}, reusing {} baseline)",
                    from.release(),
                    goal.release(),
                    self.pinned.release(),
                    from.release()
                );
            } else {
                tell!(
                    "Resuming upgrade Kix {} -> {} (reusing {} baseline)",
                    from.release(),
                    goal.release(),
                    from.release()
                );
            }
            tell!();
            return Ok(());
        }

        tell!("Upgrading Kix {} -> {}", from.release(), goal.release());
        match &self.subject {
            Subject::Input { name, clusters } if clusters.is_some() => {
                tell!(
                    "Input `{name}` in flake.nix, used by {}",
                    out::list(clusters.as_deref().unwrap_or_default())
                );
            }
            Subject::Input { .. } => {}
            Subject::Cluster { cluster, from, to } => {
                tell!("Cluster `{cluster}`, from input `{from}` to input `{to}`");
            }
        }
        if !route.without_notes.is_empty() {
            tell!("{}", out::without_notes_line(&route.without_notes));
        }
        tell!();
        let from_kix = self.kix(from)?;
        let names = self.names(&from_kix).map_err(|e| miette!("{e}"))?;
        if names.is_empty() {
            return Err(refused(format!(
                "Cannot upgrade: Kix {} found no clusters in this project.\nNo project files were modified.\nNext: add at least one cluster to the project, then run `{}` again.",
                from.release(),
                self.subject.command()
            )));
        }
        let built = self.build_all(&from_kix, from, &before);
        self.save_pins(&from_kix, &names);
        self.report.clusters = Some(names);
        let failed: Vec<String> = built.failures.iter().map(|f| f.cluster.clone()).collect();
        tell!(
            "{}",
            out::build_line(
                built.clusters.len(),
                from,
                true,
                Some(&built.clusters),
                (!failed.is_empty()).then_some(Failed::Count(&failed, built.clusters.len())),
            )
        );
        if failed.is_empty() {
            return Ok(());
        }
        self.report.build_failed(from, &built.failures);
        print_failures(&built.failures);
        tell!();
        if failed.len() == 1 {
            tell!(
                "Cannot start upgrade: cluster {} does not build with your current Kix {}.",
                failed[0],
                from.release()
            );
        } else {
            tell!(
                "Cannot start upgrade: clusters {} do not build with your current Kix {}.",
                out::list(&failed),
                from.release()
            );
        }
        tell!("No project files were modified.");
        tell!(
            "Next: fix the build on Kix {}, then run `{}` again.",
            from.release(),
            self.subject.command()
        );
        Err(Halt::Stopped(EXIT_BUILD_FAILED))
    }

    /// Write the state the steps start from. It is written before the first
    /// pin and after each step, so a project left pinned part of the way
    /// always has a state to resume from.
    pub(super) fn begin(&mut self, resume: Option<&UpgradeState>, route: &Route) -> Flow<()> {
        // Until both ends of the upgrade built every cluster, the packages in
        // use are not known, so every record counts.
        let applying = plan::applying(
            &route.records,
            &route.from,
            &route.goal,
            None,
            &route.shipped,
        );
        self.report.reached = resume.and_then(|s| {
            let built = s.steps.iter().rev().find(|step| step.result == "ok")?;
            Some(built.version.clone())
        });
        self.state = Some(UpgradeState {
            schema: state::SCHEMA.into(),
            from: route.from.release(),
            to: route.goal.release(),
            requested: Some(route.requested.clone()),
            input: match &self.subject {
                Subject::Input { name, .. } if name == kix::flake_lock::INPUT => None,
                Subject::Input { name, .. } => Some(name.clone()),
                Subject::Cluster { to, .. } => Some(to.clone()),
            },
            cluster: match &self.subject {
                Subject::Cluster { cluster, .. } => Some(cluster.clone()),
                Subject::Input { .. } => None,
            },
            clusters: self.subject.clusters(),
            status: Status::FixNeeded,
            steps: resume.map(|s| s.steps.clone()).unwrap_or_default(),
            records: by_kind(&applying),
            data_changes: data_changes(&applying),
            acknowledged: resume.map(|s| s.acknowledged.clone()).unwrap_or_default(),
            sensitive_changes: 0,
            cli_hits: Vec::new(),
            before: self.work.join("before"),
            package_ids_in_use: None,
        });
        self.save()
    }

    /// Pin and build the steps of `route`, going on from where a stopped
    /// run was.
    pub(super) fn walk(&mut self, route: &Route) -> Flow<Outcome> {
        let walk = walk_from(&self.state().steps, &route.steps, &route.goal)?;
        if self
            .state()
            .steps
            .last()
            .is_some_and(|last| last.result != "ok")
        {
            self.state_mut().steps.pop();
        }
        match walk {
            Walk::Jump => self.jump(&route.goal, &route.steps),
            Walk::Through(remaining) => self.step_through(&remaining),
        }
    }

    /// Print why the build at `failing` stopped the upgrade, save the state,
    /// and return the halt.
    pub(super) fn stopped_at(
        &mut self,
        route: &Route,
        failing: &Version,
        failures: &Failures,
    ) -> Halt {
        self.report.build_failed(failing, failures);
        print_failures(failures);
        let previous_step = route
            .steps
            .iter()
            .filter(|v| *v < failing)
            .max()
            .unwrap_or(&route.from);
        // Mark only the notes that name a package in `before/`, since the
        // failed step built only some clusters. A note that names a package
        // by the id it graduates to is not marked. Every error record is
        // printed either way.
        let marks = packages_in_use(&[self.work.join("before")]);
        let matching: Vec<Applying> = plan::applying(
            &route.records,
            previous_step,
            failing,
            marks.as_ref(),
            &route.shipped,
        )
        .into_iter()
        .filter(|a| a.record.kind == Kind::Error && plan::can_fail_build(&a.record))
        .collect();
        print_matching(&matching, previous_step, failing);
        tell!();
        for line in stopped_lines(&self.subject, failing, &route.goal, &route.steps) {
            tell!("{line}");
        }
        self.state_mut().status = Status::FixNeeded;
        if let Err(halt) = self.save() {
            return halt;
        }
        self.prune(&route.from, failing);
        Halt::Stopped(EXIT_BUILD_FAILED)
    }
}

/// Return the ids of Kix's own packages that `builds` install, each a
/// directory of every cluster exported with one version of Kix. Return
/// `None` when the set is unknown: a build cannot be read, or none of its
/// PackageInstance objects names a package. Kix 0.10.0-rc.4 and older
/// record no ids, and their builds look like that. So does a build of a
/// project that installs no Kix package, which then counts every record.
pub(super) fn packages_in_use(builds: &[PathBuf]) -> Option<BTreeSet<String>> {
    let mut in_use = BTreeSet::new();
    for dir in builds {
        match compare::package_ids(dir) {
            Ok(ids) if ids.is_empty() => return None,
            Ok(ids) => in_use.extend(ids),
            Err(e) => {
                tracing::warn!(
                    error = %e,
                    "could not read installed packages from an upgrade build, so every release note counts and none is marked with `*`"
                );
                return None;
            }
        }
    }
    Some(in_use)
}

/// Print each failed cluster's error, and where its full output is.
fn print_failures(failures: &Failures) {
    for f in failures {
        tell!();
        tell!("  Cluster {}:", f.cluster);
        for line in out::excerpt(&f.output) {
            tell!("    {line}");
        }
        if let Some(log) = &f.log {
            tell!("    Full build log: {}", log.display());
        }
    }
}

/// Print every "Config changes required" note of the releases the failed
/// step moved through, marking the notes that name a package the project's
/// clusters use.
fn print_matching(matching: &[Applying], previous: &Version, failing: &Version) {
    if matching.is_empty() {
        return;
    }
    let releases: BTreeSet<&Version> = matching.iter().map(|a| &a.release).collect();
    let several = releases.len() > 1;
    tell!();
    match (matching.len(), several) {
        (1, _) => tell!(
            "  Config change required in Kix {}:",
            matching[0].release.release()
        ),
        (_, false) => tell!(
            "  Config changes required in Kix {}:",
            matching[0].release.release()
        ),
        _ => tell!(
            "  Config changes required (Kix {} -> {}):",
            previous.release(),
            failing.release()
        ),
    }
    if matching.iter().any(|a| a.names_package_in_use()) {
        tell!("    * package used in this project");
    }
    for a in matching {
        let gutter = if a.names_package_in_use() {
            "  * "
        } else {
            "    "
        };
        let mut head = format!("{gutter}[{}]", a.reference());
        if !a.record.packages.is_empty() {
            head.push_str(&format!(" {}", out::packages(a)));
        }
        if several {
            head.push_str(&format!(" ({})", a.release.release()));
        }
        head.push(':');
        for line in out::wrap(&head, 6, &a.record.body) {
            tell!("{line}");
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_packages_in_use_are_unknown_unless_every_build_names_one() {
        let dir = tempfile::tempdir().unwrap();
        let write = |build: &str, name: &str, package: Option<&str>| {
            let d = dir.path().join(build).join("east/shop");
            std::fs::create_dir_all(&d).unwrap();
            let spec = package
                .map(|p| format!("  package: {p}\n"))
                .unwrap_or_default();
            std::fs::write(
                d.join(format!("PackageInstance-{name}.yaml")),
                format!(
                    "apiVersion: {}\nkind: PackageInstance\nmetadata:\n  name: {name}\nspec:\n  instanceName: {name}\n{spec}",
                    kix::manifest::keys::API_VERSION
                ),
            )
            .unwrap();
        };
        write("before", "sso", Some("experimental/keycloak"));
        write("before", "site", None);
        write("after", "sso", Some("keycloak"));
        write("old", "sso", None);
        let (before, after, old) = (
            dir.path().join("before"),
            dir.path().join("after"),
            dir.path().join("old"),
        );
        let both: BTreeSet<String> = ["experimental/keycloak", "keycloak"]
            .into_iter()
            .map(String::from)
            .collect();
        assert_eq!(
            packages_in_use(&[before.clone(), after.clone()]),
            Some(both)
        );
        assert_eq!(packages_in_use(&[old, after.clone()]), None);
        assert_eq!(packages_in_use(&[before, dir.path().join("gone")]), None);
    }
}
