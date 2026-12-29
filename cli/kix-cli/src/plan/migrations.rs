//! Text for what `--accept-migrations` accepts, shared by `kix deploy`,
//! `kix rollback`, `kix plan`, and `kix diff`: stateful workload
//! replacements, and objects whose data goes back to an older version. Each
//! function writes the two kinds as separate blocks, because the reader has
//! different things to do for them.

use std::fmt::Write;

use kix::cluster::data_version::{self, OlderDataVersion};
use kix::cluster::migrate::MigrationPair;
use kix::plan::document::Migration;

use crate::commands::deploy::Command;

/// One replacement as the messages name it.
pub struct Replacement {
    pub slot: String,
    pub reason: String,
    pub source: String,
    pub target: String,
    /// The fields whose change makes the run delete `source` and create it
    /// again under the same name. Empty when the build gives the workload
    /// another name.
    pub replaced: Vec<String>,
    /// The two versions when the build takes the object's data back to an
    /// older one. The object is not replaced then.
    pub older_data: Option<OlderDataVersion>,
}

impl Replacement {
    /// Return whether the run deletes the object and creates it again under
    /// the same name.
    fn same_name(&self) -> bool {
        !self.replaced.is_empty()
    }

    /// Return what the run does with the object and its data, for a
    /// replacement under the same name.
    fn same_name_fate(&self) -> String {
        format!(
            "{} will be deleted and recreated because {} cannot change in place. Replacing it deletes its stored data, and Kix does not back up or copy data.",
            self.source,
            self.replaced.join(", ")
        )
    }
}

impl From<&MigrationPair> for Replacement {
    fn from(p: &MigrationPair) -> Self {
        Replacement {
            slot: p.slot.clone(),
            reason: p.reason.clone(),
            source: p.source.display_id(),
            target: p.target.display_id(),
            replaced: p.replaced.clone(),
            older_data: p.older_data.clone(),
        }
    }
}

impl From<&Migration> for Replacement {
    fn from(m: &Migration) -> Self {
        Replacement {
            slot: m.slot.clone(),
            reason: m.reason.clone(),
            source: m.source.clone(),
            target: m.target.clone(),
            replaced: m.replaced.clone(),
            older_data: m.older_data.clone(),
        }
    }
}

/// Return the replacements `pairs` describe.
pub fn of_pairs(pairs: &[MigrationPair]) -> Vec<Replacement> {
    pairs.iter().map(Replacement::from).collect()
}

/// Split `pairs` into the replacements and the objects whose data goes back
/// to an older version.
fn split(pairs: &[Replacement]) -> (Vec<&Replacement>, Vec<(&Replacement, &OlderDataVersion)>) {
    let older = pairs
        .iter()
        .filter_map(|p| Some((p, p.older_data.as_ref()?)))
        .collect();
    let replaced = pairs.iter().filter(|p| p.older_data.is_none()).collect();
    (replaced, older)
}

/// Write a line for each object whose data goes back to an older version,
/// after `lead`.
fn write_older(out: &mut String, lead: &str, older: &[(&Replacement, &OlderDataVersion)]) {
    for (p, versions) in older {
        let _ = writeln!(out, "{lead}{} ({}) {versions}.", p.source, p.slot);
    }
}

/// Write the block that lists each replacement, four spaces in.
fn write_pairs(out: &mut String, pairs: &[&Replacement]) {
    for p in pairs {
        let _ = writeln!(out, "    {} ({}):", p.slot, p.reason);
        let _ = writeln!(out, "      - {}", p.source);
        let _ = writeln!(out, "      + {}", p.target);
    }
}

/// How the old workload of a replacement fares on deploy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SourceFate {
    /// Kept on the cluster as an orphan (no `--prune`).
    Kept,
    /// Deleted after the apply because `--prune` is set.
    Pruned,
    /// Deleted after the apply because the operator always prunes.
    OperatorPrunes,
}

/// Return the text `command` prints when it stops on `pairs` because
/// `--accept-migrations` is not set. `fate` says what the run would do with
/// each old workload.
pub fn stop(cluster: &str, pairs: &[Replacement], fate: SourceFate, command: Command) -> String {
    let (replaced, older) = split(pairs);
    let mut out = String::new();
    if !older.is_empty() {
        out.push_str(&stop_on_older(cluster, &older, fate, command));
    }
    if !replaced.is_empty() {
        if !out.is_empty() {
            out.push('\n');
        }
        out.push_str(&stop_on_replaced(cluster, &replaced, fate, command));
    }
    out
}

/// Return the text of [`stop`] for the objects whose data goes back to an
/// older version.
fn stop_on_older(
    cluster: &str,
    older: &[(&Replacement, &OlderDataVersion)],
    fate: SourceFate,
    command: Command,
) -> String {
    let noun = command.noun();
    let runner = match fate {
        SourceFate::OperatorPrunes => " --operator",
        SourceFate::Kept | SourceFate::Pruned => "",
    };
    let mut out = String::new();
    let _ = writeln!(
        out,
        "[{}] {noun} of '{cluster}' stopped: it would set an older version on {} resource(s) that hold or use data.",
        data_version::STOP_ID,
        older.len()
    );
    let _ = writeln!(out, "Nothing was applied to the cluster.");
    let _ = writeln!(out);
    write_older(&mut out, "  ", older);
    let _ = writeln!(out);
    let _ = writeln!(out, "  {}", data_version::RISK);
    let _ = writeln!(out);
    let _ = writeln!(out, "  Next:");
    let _ = writeln!(
        out,
        "    - To keep the data, keep the newer version in the cluster definition, fix the problem there, and run `kix deploy {cluster}{runner}`."
    );
    let _ = writeln!(
        out,
        "    - To run the older version, create a new instance of the package with it, and restore a backup made before the upgrade."
    );
    let _ = writeln!(
        out,
        "    - Some software can go back once its data is prepared. If its documentation says how, prepare the data, then run the same command again with `--accept-migrations`."
    );
    out
}

/// Return the text of [`stop`] for the replacements. A rollback's text
/// starts with the id of the change record that made a rollback stop here.
fn stop_on_replaced(
    cluster: &str,
    pairs: &[&Replacement],
    fate: SourceFate,
    command: Command,
) -> String {
    let n = pairs.len();
    let noun = command.noun();
    let id = match command {
        Command::Deploy => "",
        Command::Rollback => "[K3354] ",
    };
    let mut out = String::new();
    match fate {
        SourceFate::OperatorPrunes => {
            let _ = writeln!(
                out,
                "{id}{noun} of '{cluster}' refused: cannot hand {n} stateful workload replacement(s) to the operator without `--accept-migrations`."
            );
        }
        _ => {
            let _ = writeln!(
                out,
                "{id}{noun} of '{cluster}' stopped: {n} stateful workload replacement(s) require `--accept-migrations`."
            );
        }
    }
    let _ = writeln!(out, "Nothing was applied to the cluster.");
    let _ = writeln!(out);
    let _ = writeln!(out, "  Stateful workload replacements ({n}):");
    write_pairs(&mut out, pairs);
    let _ = writeln!(out);
    let _ = writeln!(out, "  What happens on {}:", noun.to_lowercase());
    for p in pairs {
        if p.same_name() {
            let _ = writeln!(out, "    - {}", p.same_name_fate());
            continue;
        }
        let line = match fate {
            SourceFate::Kept => format!(
                "{} is absent from the new build; without `--prune`, it is kept on the cluster as an orphan.",
                p.source
            ),
            SourceFate::Pruned => format!(
                "Because `--prune` is set, {} will be deleted after the apply.",
                p.source
            ),
            SourceFate::OperatorPrunes => format!(
                "The operator always prunes, so {} will be deleted after the apply.",
                p.source
            ),
        };
        let _ = writeln!(out, "    - {line}");
        let _ = writeln!(
            out,
            "    - Kix does not copy data between stateful workloads. {} will see only data already present in its storage.",
            p.target
        );
    }
    let _ = writeln!(out);
    let _ = writeln!(out, "  Next:");
    let invocation = command.invocation();
    let run = noun.to_lowercase();
    let sources = pairs
        .iter()
        .map(|p| p.source.as_str())
        .collect::<Vec<_>>()
        .join(", ");
    match fate {
        SourceFate::Kept => {
            let _ = writeln!(
                out,
                "    Prepare or migrate your data, then run the {run} with `--accept-migrations`:"
            );
            let _ = writeln!(out, "      {invocation} {cluster} --accept-migrations");
        }
        SourceFate::Pruned => {
            let _ = writeln!(
                out,
                "    Back up or migrate data from {sources} first, then run the {run} with `--accept-migrations`:"
            );
            let _ = writeln!(
                out,
                "      {invocation} {cluster} --prune --accept-migrations"
            );
        }
        SourceFate::OperatorPrunes => {
            let _ = writeln!(
                out,
                "    Back up or migrate data from {sources} first, then add `--accept-migrations`:"
            );
            let _ = writeln!(
                out,
                "      {invocation} {cluster} --operator --accept-migrations"
            );
        }
    }
    out
}

/// Return the text `kix deploy --accept-migrations` prints before it
/// continues.
pub fn accepted(pairs: &[Replacement], prune: bool) -> String {
    let (pairs, older) = split(pairs);
    let mut out = String::new();
    if !older.is_empty() {
        let _ = writeln!(
            out,
            "Data that goes back to an older version accepted (`--accept-migrations`, {}):",
            older.len()
        );
        write_older(&mut out, "    ", &older);
        let _ = writeln!(out, "  {}", data_version::RISK);
    }
    if pairs.is_empty() {
        return out;
    }
    let _ = writeln!(
        out,
        "Stateful workload replacement accepted (`--accept-migrations`, {}):",
        pairs.len()
    );
    write_pairs(&mut out, &pairs);
    for p in pairs {
        if p.same_name() {
            let _ = writeln!(out, "  {}", p.same_name_fate());
            continue;
        }
        let fate = if prune {
            format!("{} will be deleted after the apply (`--prune`).", p.source)
        } else {
            format!("{} will be kept as an orphan (no `--prune`).", p.source)
        };
        let _ = writeln!(
            out,
            "  {fate} Kix does not copy data; {} sees only data already present in its storage.",
            p.target
        );
    }
    out
}

/// The line that ends each block of a plan the user did not accept.
const WILL_STOP: &str = "  `kix deploy` will stop unless `--accept-migrations` is passed.";

/// The line that ends each block of a diff.
const REQUIRES_FLAG: &str = "  `kix deploy` requires `--accept-migrations`.";

/// Return the text `kix plan` prints for `pairs`.
pub fn plan(pairs: &[Replacement], accepted: bool) -> String {
    let (pairs, older) = split(pairs);
    let mut out = String::new();
    if !older.is_empty() {
        let note = if accepted {
            ", accepted with `--accept-migrations`"
        } else {
            ""
        };
        let _ = writeln!(
            out,
            "Data that goes back to an older version ({}{note}):",
            older.len()
        );
        write_older(&mut out, "    ", &older);
        let _ = writeln!(out, "  {}", data_version::RISK);
        if !accepted {
            let _ = writeln!(out, "{WILL_STOP}");
        }
    }
    if pairs.is_empty() {
        return out;
    }
    if accepted {
        let _ = writeln!(
            out,
            "Stateful workload replacements ({}, accepted with `--accept-migrations`):",
            pairs.len()
        );
    } else {
        let _ = writeln!(out, "Stateful workload replacements ({}):", pairs.len());
    }
    write_pairs(&mut out, &pairs);
    for p in pairs {
        if p.same_name() {
            let _ = writeln!(out, "  {}", p.same_name_fate());
            continue;
        }
        let _ = writeln!(
            out,
            "  Without `--prune`, {} is kept as an orphan; with `--prune` (or the operator), it is deleted after the apply.",
            p.source
        );
        let _ = writeln!(
            out,
            "  Kix does not copy data; {} sees only data already present in its storage.",
            p.target
        );
    }
    if !accepted {
        let _ = writeln!(out, "{WILL_STOP}");
    }
    out
}

/// Return the text `kix diff` prints for `pairs`.
pub fn diff(pairs: &[Replacement]) -> String {
    let (pairs, older) = split(pairs);
    let mut out = String::new();
    if !older.is_empty() {
        let _ = writeln!(
            out,
            "Data that goes back to an older version ({}):",
            older.len()
        );
        write_older(&mut out, "    ", &older);
        let _ = writeln!(out, "  {}", data_version::RISK);
        let _ = writeln!(out, "{REQUIRES_FLAG}");
    }
    if pairs.is_empty() {
        return out;
    }
    let _ = writeln!(out, "Stateful workload replacements ({}):", pairs.len());
    write_pairs(&mut out, &pairs);
    for p in pairs {
        if p.same_name() {
            let _ = writeln!(out, "  {}", p.same_name_fate());
            continue;
        }
        let _ = writeln!(
            out,
            "  Data migration is not automated: Kix does not copy data, and {} sees only data already present in its storage.",
            p.target
        );
    }
    let _ = writeln!(out, "{REQUIRES_FLAG}");
    out
}

/// Return the Markdown `kix plan` and `kix diff` print for `pairs`.
pub fn markdown(pairs: &[Replacement]) -> String {
    let (pairs, older) = split(pairs);
    let mut out = String::new();
    if !older.is_empty() {
        let _ = writeln!(
            out,
            "#### Data that goes back to an older version ({})",
            older.len()
        );
        let _ = writeln!(out);
        let _ = writeln!(
            out,
            "> :warning: {} `kix deploy` requires `--accept-migrations`.",
            data_version::RISK
        );
        let _ = writeln!(out);
        write_older(&mut out, "- :warning: ", &older);
    }
    if pairs.is_empty() {
        return out;
    }
    if !older.is_empty() {
        let _ = writeln!(out);
    }
    let _ = writeln!(out, "#### Stateful workload replacements ({})", pairs.len());
    let (same, renamed): (Vec<&Replacement>, Vec<&Replacement>) =
        pairs.into_iter().partition(|p| p.same_name());
    let no_copy = if renamed.is_empty() {
        ""
    } else {
        "Data migration is not automated: Kix does not copy data, and workloads using the new storage see only data already present there. "
    };
    let _ = writeln!(out);
    let _ = writeln!(
        out,
        "> :warning: {no_copy}`kix deploy` requires `--accept-migrations`."
    );
    let _ = writeln!(out);
    for p in same {
        let _ = writeln!(out, "- :warning: {}: {}", p.slot, p.same_name_fate());
    }
    if !renamed.is_empty() {
        let _ = writeln!(out, "```diff");
        for p in renamed {
            let _ = writeln!(out, "  {} ({}):", p.slot, p.reason);
            let _ = writeln!(out, "-   {}", p.source);
            let _ = writeln!(out, "+   {}", p.target);
        }
        let _ = writeln!(out, "```");
        let _ = writeln!(out);
        let _ = writeln!(
            out,
            "Without `--prune`, each old workload is kept as an orphan. With `--prune` (or the operator), it is deleted after the apply."
        );
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pair() -> Replacement {
        Replacement {
            slot: "data/postgres".into(),
            reason: "kind changed".into(),
            source: "StatefulSet/postgres@data".into(),
            target: "SGCluster/postgres@data".into(),
            replaced: Vec::new(),
            older_data: None,
        }
    }

    fn same_name() -> Replacement {
        Replacement {
            slot: "data/postgres".into(),
            reason: "spec.storageClassName changed".into(),
            source: "PersistentVolumeClaim/pgdata@data".into(),
            target: "PersistentVolumeClaim/pgdata@data".into(),
            replaced: vec!["spec.storageClassName".into()],
            older_data: None,
        }
    }

    fn older() -> Replacement {
        Replacement {
            slot: "storage/ceph".into(),
            reason: "data version 20.2.4 -> 19.2.7".into(),
            source: "CephCluster/ceph@storage".into(),
            target: "CephCluster/ceph@storage".into(),
            replaced: Vec::new(),
            older_data: OlderDataVersion::of(Some("20.2.4"), Some("19.2.7")),
        }
    }

    const GOES_BACK: &str =
        "CephCluster/ceph@storage (storage/ceph) would go back from version 20.2.4 to 19.2.7.";

    /// A stop on an older version names the object, both versions, the risk,
    /// and what to do. It does not speak of a replacement, because the
    /// object stays, and gives no command that would leave out a flag of the
    /// one that ran, such as `--only`.
    #[test]
    fn a_stop_on_an_older_version_says_what_can_happen_and_what_to_do() {
        for (fate, command, first, deploy) in [
            (
                SourceFate::Kept,
                Command::Rollback,
                "[K3398] Rollback of 'prod' stopped: it would set an older version on 1 resource(s) that hold or use data.\nNothing was applied to the cluster.\n",
                "run `kix deploy prod`.",
            ),
            (
                SourceFate::Pruned,
                Command::Deploy,
                "[K3398] Deploy of 'prod' stopped: ",
                "run `kix deploy prod`.",
            ),
            (
                SourceFate::OperatorPrunes,
                Command::Rollback,
                "[K3398] Rollback of 'prod' stopped: ",
                "run `kix deploy prod --operator`.",
            ),
        ] {
            let text = stop("prod", &[older()], fate, command);
            assert!(text.starts_with(first), "{text}");
            assert!(text.contains(&format!("\n  {GOES_BACK}\n")), "{text}");
            assert!(text.contains(data_version::RISK), "{text}");
            assert!(text.contains(deploy), "{text}");
            assert!(
                text.ends_with("run the same command again with `--accept-migrations`.\n"),
                "{text}"
            );
            assert!(!text.contains("replacement"), "{text}");
        }
    }

    /// Every view lists an older version and a replacement in blocks of
    /// their own.
    #[test]
    fn an_older_version_and_a_replacement_are_separate_blocks() {
        let pairs = [pair(), older()];
        let stopped = stop("prod", &pairs, SourceFate::Kept, Command::Rollback);
        assert!(stopped.starts_with("[K3398] "), "{stopped}");
        assert!(
            stopped.contains("\n[K3354] Rollback of 'prod' stopped: 1 "),
            "{stopped}"
        );
        for text in [
            accepted(&pairs, false),
            plan(&pairs, false),
            plan(&pairs, true),
            diff(&pairs),
            markdown(&pairs),
        ] {
            assert!(text.contains(GOES_BACK), "{text}");
            assert!(text.contains("SGCluster/postgres@data"), "{text}");
        }
        for text in [
            accepted(&pairs[1..], false),
            plan(&pairs[1..], false),
            diff(&pairs[1..]),
            markdown(&pairs[1..]),
        ] {
            assert!(text.contains(GOES_BACK), "{text}");
            assert!(!text.contains("Stateful workload"), "{text}");
        }
    }

    /// `kix diff` and a read-only plan word a same-name replacement as the
    /// deploy does, in text and in Markdown, with no source and target.
    #[test]
    fn a_diff_says_a_same_name_replacement_deletes_the_data() {
        let text = diff(&[same_name()]);
        assert!(text.contains("will be deleted and recreated"), "{text}");
        assert!(!text.contains("sees only data already present"), "{text}");
        let one = markdown(&[same_name()]);
        assert!(one.contains("- :warning: "), "{one}");
        assert!(!one.contains("```diff"), "{one}");
        assert!(one.contains("- :warning: data/postgres: "), "{one}");
        assert!(!one.contains("see only data already present"), "{one}");
        assert!(one.contains("--accept-migrations"), "{one}");
        let both = markdown(&[same_name(), pair()]);
        assert!(
            both.contains("```diff") && both.contains("- :warning: "),
            "{both}"
        );
    }

    /// A replacement under the same name says the object is deleted with
    /// its data, in the stop, the acceptance, and the plan. It says nothing
    /// of an orphan or of `--prune`.
    #[test]
    fn a_same_name_replacement_says_the_data_is_deleted() {
        let fate = "PersistentVolumeClaim/pgdata@data will be deleted and recreated because spec.storageClassName cannot change in place. Replacing it deletes its stored data, and Kix does not back up or copy data.";
        let stopped = stop("prod", &[same_name()], SourceFate::Kept, Command::Deploy);
        assert!(
            stopped.starts_with("Deploy of 'prod' stopped: 1 stateful workload replacement(s) require `--accept-migrations`.\nNothing was applied to the cluster.\n"),
            "{stopped}"
        );
        assert!(stopped.contains(&format!("    - {fate}\n")), "{stopped}");
        assert!(!stopped.contains("orphan"), "{stopped}");
        let accepted = accepted(&[same_name()], true);
        assert!(accepted.contains(&format!("  {fate}\n")), "{accepted}");
        assert!(!accepted.contains("--prune"), "{accepted}");
        let planned = plan(&[same_name()], false);
        assert!(planned.contains(&format!("  {fate}\n")), "{planned}");
        assert!(!planned.contains("orphan"), "{planned}");
    }

    /// A stop says nothing was applied, lists the pair, and gives the
    /// command with the flags the fate needs.
    #[test]
    fn a_stop_says_nothing_was_applied_and_names_the_flag() {
        let text = stop("prod", &[pair()], SourceFate::Pruned, Command::Deploy);
        assert!(
            text.contains("Nothing was applied to the cluster."),
            "{text}"
        );
        assert!(text.contains("    data/postgres (kind changed):\n      - StatefulSet/postgres@data\n      + SGCluster/postgres@data\n"), "{text}");
        assert!(
            text.contains("kix deploy prod --prune --accept-migrations"),
            "{text}"
        );
        let kept = stop("prod", &[pair()], SourceFate::Kept, Command::Deploy);
        assert!(kept.contains("kept on the cluster as an orphan"), "{kept}");
        let operator = stop(
            "prod",
            &[pair()],
            SourceFate::OperatorPrunes,
            Command::Deploy,
        );
        assert!(
            operator.starts_with("Deploy of 'prod' refused"),
            "{operator}"
        );
    }

    /// A rollback stops on the same migration and names its own command,
    /// with the id of the change that made it stop.
    #[test]
    fn a_rollback_stop_names_kix_rollback() {
        let text = stop("prod", &[pair()], SourceFate::Kept, Command::Rollback);
        assert!(
            text.starts_with("[K3354] Rollback of 'prod' stopped"),
            "{text}"
        );
        assert!(
            text.contains("kix rollback prod --accept-migrations"),
            "{text}"
        );
        assert!(!text.contains("kix deploy"), "{text}");
    }
}
