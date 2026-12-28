//! What a stopped `kix upgrade` goes on from. It is kept in Kix's cache on
//! the computer that runs the upgrade, beside the builds it compares with.

use std::path::{Path, PathBuf};

use kix::flake_lock::{self, INPUT, LockError, ProjectKix};
use miette::miette;
use serde::{Deserialize, Serialize};

use super::halt::{Flow, refused};
use super::run::cache_dir;
use super::subject::{self, Subject};

/// The file in the project that Kix 0.15 and older keep the state in.
const PROJECT_FILE: &str = "kix-upgrade.json";

/// The result of a step that waits for a person to edit a project file.
pub(super) const EDIT_NEEDED: &str = "edit-needed";

/// One version the upgrade built the project with.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Step {
    pub version: String,
    /// `ok`, `failed`, [`EDIT_NEEDED`], or `started` while the step runs or
    /// when it stopped before it built anything.
    pub result: String,
}

/// An upgrade that has not finished. A run writes it before each step and
/// deletes it when the last step has built every cluster.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UpgradeState {
    pub from: String,
    pub to: String,
    /// The `--to` value the upgrade started with, or `latest`. A resumed run
    /// without `--to` asks for it again. Kix 0.10.0-rc.4 and older did not
    /// write it, and a resume of their state needs `--to`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub requested: Option<String>,
    /// The input of flake.nix the upgrade moved, when it is not `kix`, or
    /// the input a cluster moved to.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub input: Option<String>,
    /// The cluster the upgrade moved to another input.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cluster: Option<String>,
    /// The version the last run left the project pinned to. Kix 0.15 and
    /// older did not record it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pinned: Option<String>,
    pub steps: Vec<Step>,
}

/// An unfinished upgrade that the next run goes on with.
#[derive(Debug)]
pub struct Unfinished {
    pub state: UpgradeState,
    /// The file that holds the state.
    file: PathBuf,
}

/// The contents of [`PROJECT_FILE`] that this Kix still reads.
#[derive(Debug, Deserialize)]
struct ProjectFile {
    status: String,
    /// The builds made with the version the upgrade started from.
    before: PathBuf,
    #[serde(flatten)]
    state: UpgradeState,
}

impl UpgradeState {
    pub(super) fn path(project: &Path) -> PathBuf {
        cache_dir(project).join("unfinished.json")
    }

    /// Write the state of the upgrade of `project`, and delete the
    /// [`PROJECT_FILE`] an older Kix left there.
    pub fn write(&self, project: &Path) -> Flow<()> {
        let path = Self::path(project);
        let text = serde_json::to_string_pretty(self).expect("the state serializes");
        path.parent()
            .map_or(Ok(()), std::fs::create_dir_all)
            .and_then(|()| std::fs::write(&path, text))
            .map_err(|e| miette!("could not write {}: {e}", path.display()))?;
        ProjectFile::delete(project)
    }

    /// Delete the state of the upgrade of `project` from the cache.
    pub fn forget(project: &Path) -> Flow<()> {
        let path = Self::path(project);
        match std::fs::remove_file(&path) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
                Err(miette!("could not delete {}: {e}", path.display()).into())
            }
            _ => Ok(()),
        }
    }

    /// Forget every upgrade of `project`, also the one an older Kix recorded in
    /// [`PROJECT_FILE`].
    pub fn discard(project: &Path) -> Flow<()> {
        Self::forget(project)?;
        ProjectFile::delete(project)
    }

    /// Return the state in the cache, or `None` when there is none or
    /// another version of Kix wrote one that this Kix cannot read.
    fn cached(project: &Path) -> Option<Self> {
        let path = Self::path(project);
        let text = std::fs::read_to_string(&path).ok()?;
        serde_json::from_str(&text)
            .inspect_err(|e| {
                tracing::warn!(path = %path.display(), error = %e, "could not read the state of an unfinished upgrade, so the upgrade starts again");
            })
            .ok()
    }

    /// Return the unfinished upgrade of `project` that the next run goes on
    /// with. Return `None` when there is none, or when the project is no
    /// longer where that upgrade left it.
    pub fn unfinished(project: &Path) -> Flow<Option<Unfinished>> {
        let held = ProjectFile::read(project)?.and_then(|file| file.unfinished_here(project));
        let found = match held {
            Some(state) => Some((state, project.join(PROJECT_FILE))),
            None => Self::cached(project).map(|state| (state, Self::path(project))),
        };
        Ok(found
            .filter(|(s, _)| s.before(project).is_dir() && s.is_where_it_left(project))
            .map(|(state, file)| Unfinished { state, file }))
    }

    /// Return the folder of the builds made with the version the upgrade
    /// started from.
    fn before(&self, project: &Path) -> PathBuf {
        let work = match (&self.cluster, self.input.as_deref()) {
            (Some(cluster), _) => subject::cluster_folder(cluster),
            (None, Some(input)) if input != INPUT => subject::input_folder(input),
            (None, _) => return cache_dir(project).join("before"),
        };
        cache_dir(project).join(work).join("before")
    }

    /// Return whether `project` is still where this upgrade left it: the
    /// cluster is under its new input, or `flake.lock` pins the version the
    /// last run left there. It is not after someone restored the files from
    /// git or upgraded the project in another way, and the old builds then no
    /// longer match the project.
    ///
    /// While `flake.lock` pins the version the upgrade started from, only an
    /// upgrade that waits for an edit goes on. Any other one has changed
    /// nothing yet, and starts again with new builds.
    fn is_where_it_left(&self, project: &Path) -> bool {
        let input = self.input.as_deref().unwrap_or(INPUT);
        if let Some(cluster) = &self.cluster {
            return kix::versions::Versions::read(project)
                .ok()
                .flatten()
                .is_some_and(|v| v.input_of(cluster) == Some(input));
        }
        let pinned = match flake_lock::project_kix_on(project, &[], input) {
            Ok(ProjectKix::Release(v)) => v.release(),
            Err(LockError::TagMoved { locked, .. }) => locked.release(),
            Ok(ProjectKix::Development(_)) | Err(_) => return false,
        };
        let Some(last) = self.steps.last() else {
            return false;
        };
        // A run that was cut off may have pinned its last step without
        // recording it.
        if last.version == pinned {
            return true;
        }
        let left_there = match &self.pinned {
            Some(left) => *left == pinned,
            None => {
                self.steps.iter().any(|s| s.version == pinned)
                    || (self.steps.len() == 1 && self.from == pinned)
            }
        };
        left_there && (pinned != self.from || last.result == EDIT_NEEDED)
    }
}

impl Unfinished {
    /// Refuse to run `subject` while this upgrade of something else has not
    /// finished.
    pub(super) fn refuse_other(&self, subject: &Subject) -> Flow<()> {
        if subject.wrote(&self.state) {
            return Ok(());
        }
        let other = subject::command_of(&self.state);
        Err(refused(format!(
            "Cannot run `{}`: an earlier `{other}` run to Kix {} has not finished.\nNo project files were modified.\nNext: run `{other}` to finish that upgrade, or delete {} to discard it.",
            subject.command(),
            self.state.to,
            self.file.display()
        )))
    }
}

impl ProjectFile {
    /// Read [`PROJECT_FILE`] in `project`. A missing file is `Ok(None)`.
    fn read(project: &Path) -> Flow<Option<Self>> {
        let path = project.join(PROJECT_FILE);
        let text = match std::fs::read_to_string(&path) {
            Ok(text) => text,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(miette!("could not read {}: {e}", path.display()).into()),
        };
        serde_json::from_str(&text).map(Some).map_err(|e| {
            refused(format!(
                "Cannot read {}, the state an older version of Kix kept: {e}.\nNo project files were modified.\nNext: delete the file, then run the upgrade again.",
                path.display()
            ))
        })
    }

    /// Delete [`PROJECT_FILE`] in `project`, when there is one.
    fn delete(project: &Path) -> Flow<()> {
        let path = project.join(PROJECT_FILE);
        match std::fs::remove_file(&path) {
            Ok(()) => {
                tell!(
                    "Deleted {PROJECT_FILE}, which Kix no longer uses. If it is in git, commit the deletion."
                );
                Ok(())
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(miette!("could not delete {}: {e}", path.display()).into()),
        }
    }

    /// Return the upgrade the file holds when it has not finished and its
    /// first builds are in this computer's cache.
    fn unfinished_here(mut self, project: &Path) -> Option<UpgradeState> {
        let waits_for_edit = self.status == "edit-needed";
        if waits_for_edit && let Some(last) = self.state.steps.last_mut() {
            last.result = EDIT_NEEDED.into();
        }
        let unfinished = waits_for_edit || self.status == "fix-needed";
        (unfinished && self.before == self.state.before(project)).then_some(self.state)
    }
}
