//! The state of one `kix upgrade` run, and pinning and building one step.

use std::path::{Path, PathBuf};

use kix::installs;
use kix::release::{self, Source};
use kix::version::Version;
use kix::version::policy::Requirement;
use miette::miette;

use super::halt::{Flow, Halt, refused};
use super::out::{self, Failed};
use super::pin::{self, edit_message};
use super::report::{UpgradeReport, UpgradeResult};
use super::state::{EDIT_NEEDED, Step, UpgradeState};
use super::subject::Subject;
use super::subprocess::{clusters, new_command_line, run_kix};
use super::target::LATEST;
use super::{EXIT_BUILD_FAILED, EXIT_NEEDS_PERSON};
use crate::exit::Exit;
use kix::flake_lock::INPUT;

/// One cluster that failed to build.
pub(super) struct Failure {
    pub(super) cluster: String,
    /// What the build printed.
    pub(super) output: String,
    /// The file that holds `output`.
    pub(super) log: Option<PathBuf>,
}

/// The clusters that failed to build.
pub(super) type Failures = Vec<Failure>;

/// What [`Run::build_all`] did.
pub(super) struct Built {
    pub(super) clusters: Vec<String>,
    pub(super) failures: Failures,
}

/// The version the steps reached, or the step that failed and why.
pub(super) type Outcome = std::result::Result<Version, (Version, Failures)>;

/// One `kix upgrade` run: what it installed, and where it builds.
pub(super) struct Run<'r> {
    /// What the run moves: an input, or a cluster.
    pub(super) subject: Subject,
    pub(super) dir: PathBuf,
    pub(super) source: Source,
    pub(super) work: PathBuf,
    pub(super) installed_here: Vec<installs::Install>,
    /// The version the upgrade started from.
    pub(super) from: Version,
    /// The version the project is pinned to now, whose release tag
    /// `flake.nix` may name.
    pub(super) pinned: Version,
    /// Where a later run goes on from, once the steps begin.
    pub(super) state: Option<UpgradeState>,
    pub(super) verbose: bool,
    pub(super) report: &'r mut UpgradeReport,
}

impl Run<'_> {
    pub(super) fn state(&self) -> &UpgradeState {
        self.state.as_ref().expect("the steps run with a state")
    }

    pub(super) fn state_mut(&mut self) -> &mut UpgradeState {
        self.state.as_mut().expect("the steps run with a state")
    }

    /// Save the state, with the version the project is pinned to now.
    pub(super) fn save(&mut self) -> Flow<()> {
        self.state_mut().pinned = Some(self.pinned.release());
        self.state().write(&self.dir)
    }

    /// Return the `kix` of `version`, installing it first when needed.
    pub(super) fn kix(&mut self, version: &Version) -> Flow<PathBuf> {
        if let Some(i) = installs::installed()
            .into_iter()
            .find(|i| &i.version == version)
        {
            return Ok(i.bin());
        }
        let system = release::system().map_err(|e| miette!("{e}"))?;
        // A withdrawn baseline installs with warnings meant for someone who
        // stays on it. The upgrade is leaving it, so they are not printed.
        let installed = release::install(
            &Requirement::Exact(version.clone()),
            &system,
            &self.source,
            false,
            &|_| {},
        );
        let installed = match installed {
            Ok(i) => i,
            Err(e) if self.state.is_some() => {
                let v = version.release();
                // Once the project is pinned to a step, a rerun resumes.
                let next = if self.pinned == self.from {
                    format!("run `{}` again", self.command())
                } else {
                    format!("run `{}` to resume at Kix {v}", self.command())
                };
                return Err(refused(format!(
                    "Installing Kix {v}... failed\n\nCannot download Kix {v}: {}.\n{}\nNext: check your network connection, then {next}.",
                    e.to_string().trim_end_matches('.'),
                    self.left(),
                )));
            }
            Err(e) => {
                tell!("Installing Kix {}... failed", version.release());
                return Err(miette!("{e}").into());
            }
        };
        if installed.downloaded {
            tell!("Installing Kix {}... ok", version.release());
            self.installed_here.push(installed.install.clone());
        }
        Ok(installed.install.bin())
    }

    /// Save the state, print `message`, remove what this run installed, and
    /// return the halt that exits with `code`. The report says `result`, and
    /// the last step records that it waits when a person must edit a file.
    fn stop(&mut self, result: UpgradeResult, message: &str, code: Exit) -> Halt {
        self.report.result = result;
        self.report.message = Some(message.to_string());
        if result == UpgradeResult::EditNeeded
            && let Some(last) = self.state_mut().steps.last_mut()
        {
            last.result = EDIT_NEEDED.into();
        }
        if let Err(halt) = self.save() {
            return halt;
        }
        tell!();
        tell!("{message}");
        let (from, pinned) = (self.from.clone(), self.pinned.clone());
        self.prune(&from, &pinned);
        Halt::Stopped(code)
    }

    /// Return the command that runs this upgrade again. It names the version
    /// asked for, because a run that pinned nothing starts again.
    fn command(&self) -> String {
        let command = self.subject.command();
        match (&self.subject, self.state().requested.as_deref()) {
            (Subject::Input { .. }, Some(to)) if to != LATEST => format!("{command} --to {to}"),
            _ => command,
        }
    }

    /// Return the sentence that says what the run left the project on.
    fn left(&self) -> String {
        if self.pinned == self.from {
            "flake.nix and flake.lock were not changed.".to_string()
        } else {
            format!(
                "{} (the {} baseline build is cached on this computer).",
                self.subject.left_on(&self.pinned),
                self.from.release()
            )
        }
    }

    /// Return the text of the stop for an edit a person must make in
    /// `flake.nix`.
    fn edit_message(&self, edit: &kix::pin_library::HandEdit) -> String {
        edit_message(edit, &self.left(), &self.command())
    }

    /// Return the clusters this run builds. A project with a `[versions]`
    /// table names them there. Otherwise `kix` lists every cluster.
    pub(super) fn names(&self, kix: &Path) -> std::result::Result<Vec<String>, String> {
        match self.subject.clusters() {
            Some(names) => Ok(names),
            None => clusters(kix, &self.dir),
        }
    }

    /// Pin the input `input` to `version`, and return the `kix` of that
    /// version. The version is installed only after Kix knows it can make
    /// the flake.nix edit.
    fn pin_step(&mut self, input: &str, version: &Version) -> Flow<PathBuf> {
        let command = self.command();
        let plan = match pin::prepare(&self.dir, input, Some(&self.pinned), version, &command) {
            Ok(plan) => plan,
            Err(pin::PinError::Edit(edit)) => {
                let message = self.edit_message(&edit);
                return Err(self.stop(UpgradeResult::EditNeeded, &message, EXIT_NEEDS_PERSON));
            }
            Err(pin::PinError::ByHand(message)) => {
                return Err(self.stop(UpgradeResult::EditNeeded, &message, EXIT_NEEDS_PERSON));
            }
            Err(pin::PinError::Lock(message)) => {
                return Err(self.stop(UpgradeResult::Error, &message, EXIT_BUILD_FAILED));
            }
            Err(e) => return Err(miette!("{e}").into()),
        };
        let kix = self.kix(version)?;
        match pin::pin(Some(&self.pinned), version, &plan, &command) {
            Ok(files) => {
                if !files.is_empty() {
                    let pinned = if input == INPUT {
                        "project".to_string()
                    } else {
                        format!("input `{input}`")
                    };
                    tell!(
                        "Pinned {pinned} to Kix {} (updated {})",
                        version.release(),
                        out::list(&files)
                    );
                }
                Ok(kix)
            }
            Err(pin::PinError::Lock(message)) => {
                Err(self.stop(UpgradeResult::Error, &message, EXIT_BUILD_FAILED))
            }
            Err(pin::PinError::ByHand(message)) => {
                Err(self.stop(UpgradeResult::EditNeeded, &message, EXIT_NEEDS_PERSON))
            }
            Err(pin::PinError::Edit(edit)) => {
                let message = self.edit_message(&edit);
                Err(self.stop(UpgradeResult::EditNeeded, &message, EXIT_NEEDS_PERSON))
            }
            Err(e) => Err(miette!("{e}").into()),
        }
    }

    /// List `cluster` under the input `to` in `[versions]`, and return the
    /// `kix` of `version`, the version that input pins.
    fn move_step(&mut self, cluster: &str, to: &str, version: &Version) -> Flow<PathBuf> {
        let kix = self.kix(version)?;
        let listed = kix::versions::Versions::read(&self.dir)
            .ok()
            .flatten()
            .is_some_and(|v| v.input_of(cluster) == Some(to));
        if listed {
            return Ok(kix);
        }
        if let Err(e) = kix::versions::move_cluster(&self.dir, cluster, to) {
            let message = format!(
                "{e}\nNext: make that change, then run `{}` again.",
                self.command()
            );
            return Err(self.stop(UpgradeResult::EditNeeded, &message, EXIT_NEEDS_PERSON));
        }
        tell!(
            "Moved cluster `{cluster}` to input `{to}` on Kix {} (updated kix.toml)",
            version.release()
        );
        Ok(kix)
    }

    /// Set the result of the step in progress, and save the state.
    fn finish_step(&mut self, result: &str) -> Flow<()> {
        let step = self
            .state_mut()
            .steps
            .last_mut()
            .expect("a step is in progress");
        step.result = result.to_string();
        self.save()
    }

    /// Move the project to `version` and build its clusters. A first try of
    /// the target (`jump`) names the failed clusters only.
    fn step(&mut self, version: &Version, jump: bool) -> Flow<std::result::Result<(), Failures>> {
        // A step that waited for an edit keeps waiting until Kix has pinned
        // it, so a stop before the pin does not lose the edit.
        match self.state_mut().steps.last_mut() {
            Some(last) if last.result == EDIT_NEEDED => last.version = version.release(),
            _ => self.state_mut().steps.push(Step {
                version: version.release(),
                result: "started".into(),
            }),
        }
        self.save()?;
        let kix = match self.subject.clone() {
            Subject::Input { name, .. } => self.pin_step(&name, version)?,
            Subject::Cluster { cluster, to, .. } => self.move_step(&cluster, &to, version)?,
        };
        self.pinned = version.clone();
        self.save()?;
        let out_dir = self.work.join(version.release());
        let built = self.build_all(&kix, version, &out_dir);
        if !built.clusters.is_empty() {
            self.report.clusters = Some(built.clusters.clone());
        }
        let failed: Vec<String> = built.failures.iter().map(|f| f.cluster.clone()).collect();
        let how = if failed.is_empty() {
            None
        } else if jump {
            Some(Failed::Names(&failed))
        } else {
            Some(Failed::Count(&failed, built.clusters.len()))
        };
        tell!(
            "{}",
            out::build_line(built.clusters.len(), version, false, None, how)
        );
        if built.failures.is_empty() {
            self.finish_step("ok")?;
            self.report.reached = Some(version.release());
            Ok(Ok(()))
        } else {
            self.finish_step("failed")?;
            Ok(Err(built.failures))
        }
    }

    /// Move straight to `goal`. When the project does not build with it,
    /// take `steps` one at a time.
    pub(super) fn jump(&mut self, goal: &Version, steps: &[Version]) -> Flow<Outcome> {
        let single = steps.len() <= 1;
        match self.step(goal, !single)? {
            Ok(()) => Ok(Ok(goal.clone())),
            Err(failures) if single => Ok(Err((goal.clone(), failures))),
            Err(_) => {
                let plan: Vec<String> = steps.iter().map(Version::release).collect();
                tell!(
                    "Stepping one minor release at a time ({}):",
                    plan.join(" -> ")
                );
                self.step_through(steps)
            }
        }
    }

    /// Take each of `steps` in turn, and stop at the first that fails.
    pub(super) fn step_through(&mut self, steps: &[Version]) -> Flow<Outcome> {
        let mut last = None;
        for v in steps {
            if let Err(failures) = self.step(v, false)? {
                return Ok(Err((v.clone(), failures)));
            }
            last = Some(v.clone());
        }
        Ok(Ok(last.expect("a stepping upgrade has at least one step")))
    }

    /// Build every cluster of the project with `kix`, Kix `version`, into
    /// `out/<cluster>`, keeping each failed cluster's output in a log file.
    pub(super) fn build_all(&self, kix: &Path, version: &Version, out: &Path) -> Built {
        let failure = |cluster: &str, output: String| Failure {
            cluster: cluster.to_string(),
            output,
            log: None,
        };
        if out.exists()
            && let Err(e) = installs::remove_tree(out)
        {
            return Built {
                clusters: Vec::new(),
                failures: vec![failure(
                    "(cluster list)",
                    format!("could not clear {}: {e}", out.display()),
                )],
            };
        }
        if let Some(parent) = out.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let names = match self.names(kix) {
            Ok(names) => names,
            Err(e) => {
                return Built {
                    clusters: Vec::new(),
                    failures: vec![failure("(cluster list)", e)],
                };
            }
        };
        let logs = self.work.join("logs").join(version.release());
        let mut failures = Vec::new();
        for cluster in &names {
            let dest = out.join(cluster);
            let dest_text = dest.display().to_string();
            let keep_metadata: &[&str] = if new_command_line(version) {
                &["--with-kix-metadata"]
            } else {
                &["--for", "audit"]
            };
            let args = [
                &["export", cluster.as_str(), "--out", &dest_text][..],
                keep_metadata,
            ]
            .concat();
            if let Err(output) = run_kix(kix, &self.dir, &args) {
                let path = logs.join(format!("{cluster}.log"));
                let log = std::fs::create_dir_all(&logs)
                    .and_then(|()| std::fs::write(&path, &output))
                    .ok()
                    .map(|()| path);
                failures.push(Failure {
                    cluster: cluster.clone(),
                    output,
                    log,
                });
            }
        }
        if failures.is_empty() {
            let _ = std::fs::create_dir_all(out);
        }
        Built {
            clusters: names,
            failures,
        }
    }

    /// Remove each version this run installed, except `from` and `kept`.
    pub(super) fn prune(&self, from: &Version, kept: &Version) {
        let mut first = true;
        for i in &self.installed_here {
            if &i.version == from || &i.version == kept {
                continue;
            }
            match installs::remove_tree(&i.dir) {
                Ok(()) if self.verbose => {
                    if first {
                        tell!();
                        first = false;
                    }
                    tell!("Removed temporary Kix {}.", i.version.release())
                }
                Ok(()) => {}
                Err(e) => {
                    tracing::warn!(path = %i.dir.display(), error = %e, "could not remove a version of Kix")
                }
            }
        }
    }
}

/// Return the directory under Kix's cache directory that `kix upgrade` keeps
/// for the project in `dir`.
pub(super) fn cache_dir(dir: &Path) -> PathBuf {
    use sha2::Digest;
    let digest = sha2::Sha256::digest(dir.as_os_str().as_encoded_bytes());
    let key: String = digest.iter().take(8).map(|b| format!("{b:02x}")).collect();
    kix::eval::store::default_cache_dir()
        .join("upgrade")
        .join(key)
}

/// Return the directory of the builds of an upgrade of `subject` in the
/// project in `dir`. Each input and each cluster that moves has its own.
pub(super) fn work_dir(dir: &Path, subject: &Subject) -> PathBuf {
    let work = cache_dir(dir);
    match subject.work_name() {
        Some(name) => work.join(name),
        None => work,
    }
}
