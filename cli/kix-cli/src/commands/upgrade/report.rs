//! The JSON and YAML output of `kix upgrade`, for a program that runs it.
//!
//! The run fills one [`UpgradeReport`] as it goes, so the program gets the
//! same document however the run ends. Everything a person reads goes to
//! stderr then ([`tell!`](super::tell)).

use std::path::PathBuf;

use serde::Serialize;

use super::halt::{Flow, Halt};
use super::pins::PinReport;
use super::plan::{self, Applying};
use super::route::Route;
use super::run::Failures;
use super::state::Status;
use super::subject::Subject;
use crate::exit::Exit;
use crate::output::CommandResponse;
use kix::version::Version;

/// The version of [`UpgradeReport`]. Set it to the day's date when the
/// document changes in a way that is not backward compatible.
pub const SCHEMA_VERSION: &str = "2026-12-28";

/// How an upgrade ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, schemars::JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum UpgradeResult {
    /// The project is on `target`. Every cluster built, and Kix found
    /// nothing for a person to review.
    Upgraded,
    /// The project is on `target` and every cluster built. A person should
    /// review what changed before a deploy.
    NeedsReview,
    /// The project is on `reached`, and every cluster must be deployed with
    /// that version before the upgrade can go on to `target`.
    RequiredStop,
    /// A cluster did not build. `failed` says which, and with which version.
    /// The project is pinned to that version, except when it did not build
    /// with `from` either: then no file changed.
    BuildFailed,
    /// The upgrade waits for an edit in the project that Kix could not make,
    /// or for a decision on an image pin.
    /// `message` says which.
    EditNeeded,
    /// Kix changed the project and had no builds to compare, such as for a
    /// project that pinned no version of Kix before.
    NotCompared,
    /// The project already is where the command would move it.
    NothingToDo,
    /// `--dry-run`: no file changed.
    DryRun,
    /// The upgrade did not start or could not go on. `message` says why.
    Error,
}

/// A cluster that did not build.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, schemars::JsonSchema)]
pub struct FailedCluster {
    /// The cluster, or `(cluster list)` when Kix could not list the
    /// project's clusters with this version.
    pub cluster: String,
    /// What the build printed.
    pub error: String,
    /// The file on this machine that holds `error`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub log: Option<PathBuf>,
}

/// The build that stopped the upgrade.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, schemars::JsonSchema)]
pub struct Failed {
    /// The version of Kix the clusters did not build with.
    pub version: String,
    pub clusters: Vec<FailedCluster>,
}

/// A release note of the upgrade.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, schemars::JsonSchema)]
pub struct Note {
    /// The note's id, such as `K0001`, or its name when it has none.
    pub reference: String,
    /// The release that made the change.
    pub release: String,
    /// `error` (Kix stops with an error until the project changes),
    /// `silent` (the result differs without an error), `note`, `security`,
    /// `added`, `changed`, or `fixed`.
    pub kind: String,
    /// Whether the change moves stored data or reads it in another way.
    pub touches_data: bool,
    /// The packages the note is about. Empty when it is not about particular
    /// packages.
    pub packages: Vec<String>,
    /// The text of the note, in Markdown.
    pub body: String,
}

/// What `kix upgrade -o json` prints.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, schemars::JsonSchema)]
pub struct UpgradeReport {
    /// A date string, which changes only when the document changes in a way
    /// that is not backward compatible.
    pub schema_version: String,
    pub result: UpgradeResult,
    /// Why the upgrade did not go on. Set for `error` and `edit_needed`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    /// The input of flake.nix the upgrade moves, or the input the cluster
    /// moves to. `null` when the upgrade stopped before it knew.
    pub input: Option<String>,
    /// The cluster the upgrade moves to another input. `null` for the
    /// upgrade of an input.
    pub cluster: Option<String>,
    /// The clusters the upgrade moves. `null` when Kix did not list them,
    /// such as in a dry run or when there was nothing to do.
    pub clusters: Option<Vec<String>>,
    /// The version of Kix the project was on when the upgrade started.
    /// `null` when it pinned none, or the upgrade stopped before it knew.
    pub from: Option<String>,
    /// The version of Kix the upgrade was asked to reach, or the one Kix
    /// chose when it was not asked for one. `null` when the upgrade stopped
    /// before it knew.
    pub target: Option<String>,
    /// The newest version after `from` that every cluster built with. `null`
    /// when there is none.
    pub reached: Option<String>,
    /// The build that stopped the upgrade. Set for `build_failed`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failed: Option<Failed>,
    /// The release notes from `from` up to `target`, or up to the release a
    /// required stop ends the upgrade at. Oldest release first. Once every
    /// cluster built, notes that are only about packages no cluster installs
    /// are left out, unless the builds do not say which packages they
    /// install.
    pub notes: Vec<Note>,
    /// The instance pins this run removed, left for a reason, or stopped
    /// for. Empty when there are none.
    pub pins: Vec<PinReport>,
}

impl UpgradeReport {
    pub(super) fn new() -> Self {
        UpgradeReport {
            schema_version: SCHEMA_VERSION.to_string(),
            result: UpgradeResult::NothingToDo,
            message: None,
            input: None,
            cluster: None,
            clusters: None,
            from: None,
            target: None,
            reached: None,
            failed: None,
            notes: Vec::new(),
            pins: Vec::new(),
        }
    }

    /// Record what the upgrade moves.
    pub(super) fn subject(&mut self, subject: &Subject) {
        self.clusters = subject.clusters();
        match subject {
            Subject::Input { name, .. } => self.input = Some(name.clone()),
            Subject::Cluster { cluster, to, .. } => {
                self.input = Some(to.clone());
                self.cluster = Some(cluster.clone());
            }
        }
    }

    /// Record the version the project is on and the one it was asked to
    /// reach.
    pub(super) fn versions(&mut self, from: Option<&Version>, target: Option<&Version>) {
        self.from = from.map(Version::release);
        self.target = target.map(Version::release);
    }

    /// Record every note on `route`. Which packages the clusters install is
    /// known only once they built.
    pub(super) fn route(&mut self, route: &Route) {
        let (from, goal) = (&route.from, &route.goal);
        self.notes(&plan::applying(
            &route.records,
            from,
            goal,
            None,
            &route.shipped,
        ));
    }

    /// Record the notes that can change the project's clusters.
    pub(super) fn notes(&mut self, applying: &[Applying]) {
        self.notes = applying
            .iter()
            .filter(|a| a.touches_project)
            .map(|a| Note {
                reference: a.reference(),
                release: a.release.release(),
                kind: a.record.kind.name().to_string(),
                touches_data: a.record.touches_data,
                packages: a.record.packages.clone(),
                body: a.record.body.trim().to_string(),
            })
            .collect();
    }

    /// Record that `failures` stopped the upgrade at Kix `version`.
    pub(super) fn build_failed(&mut self, version: &Version, failures: &Failures) {
        self.result = UpgradeResult::BuildFailed;
        self.failed = Some(Failed {
            version: version.release(),
            clusters: failures
                .iter()
                .map(|f| FailedCluster {
                    cluster: f.cluster.clone(),
                    error: f.output.clone(),
                    log: f.log.clone(),
                })
                .collect(),
        });
    }

    /// Record the state a run ends in. A run that needs a fix without a
    /// failed build could not lock the version.
    pub(super) fn finished(&mut self, status: Status) {
        self.result = match status {
            Status::Done => UpgradeResult::Upgraded,
            Status::NeedsPerson => UpgradeResult::NeedsReview,
            Status::RequiredStop => UpgradeResult::RequiredStop,
            Status::EditNeeded => UpgradeResult::EditNeeded,
            Status::FixNeeded => UpgradeResult::Error,
        };
    }

    /// Record why the run ended early, when `end` says so.
    pub(super) fn ended(&mut self, end: &Flow<Exit>) {
        let why = match end {
            Err(Halt::Refused(text)) => text.clone(),
            Err(Halt::Error(report)) => {
                let help = report.help().map(|h| format!("\n{h}"));
                format!("{report}{}", help.unwrap_or_default())
            }
            Err(Halt::Stopped(_)) | Ok(_) => return,
        };
        self.result = UpgradeResult::Error;
        self.message = Some(why);
    }
}

impl CommandResponse for UpgradeReport {
    /// Return nothing: the run has printed its text as it went.
    fn text(&self) -> String {
        String::new()
    }
}
