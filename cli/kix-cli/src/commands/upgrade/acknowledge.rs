//! Acknowledge data migrations, refuse a deploy while one is not
//! acknowledged, and say in a plan that the deploy would be refused.

use std::path::Path;

use miette::{Result, miette};

use super::halt::{Flow, refused};
use super::out;
use super::state::{DataChange, UpgradeState};
use crate::exit::{Exit, Stopped};

/// Add `refs` to the acknowledged data changes in `kix-upgrade.json`.
pub(super) fn acknowledge(dir: &Path, refs: &[String]) -> Flow<()> {
    let Some(mut state) = UpgradeState::read(dir).map_err(|e| miette!("{e}"))? else {
        return Err(refused(format!(
            "No kix-upgrade.json found in {}; nothing to acknowledge.",
            dir.display()
        )));
    };
    let mut wanted = Vec::new();
    for r in refs {
        let id = kix::changes::normalize_id(r).unwrap_or_else(|| r.clone());
        if !state.data_changes.iter().any(|d| d.reference == id) {
            let pending: Vec<&str> = state
                .unacknowledged()
                .iter()
                .map(|d| d.reference.as_str())
                .collect();
            return Err(refused(if pending.is_empty() {
                format!(
                    "`{r}` is not a pending data migration in kix-upgrade.json (no pending data migrations)."
                )
            } else {
                format!(
                    "`{r}` is not a pending data migration in kix-upgrade.json (pending: {}).",
                    out::list(&pending)
                )
            }));
        }
        wanted.push(id);
    }
    for id in &wanted {
        if !state.acknowledged.contains(id) {
            state.acknowledged.push(id.clone());
        }
    }
    state.write(dir).map_err(|e| miette!("{e}"))?;
    let acked = out::list(&wanted);
    let remaining: Vec<&str> = state
        .unacknowledged()
        .iter()
        .map(|d| d.reference.as_str())
        .collect();
    match remaining.len() {
        0 => println!("Acknowledged {acked} in kix-upgrade.json. You can now run `kix deploy`."),
        1 => println!(
            "Acknowledged {acked} in kix-upgrade.json. 1 data migration still requires `--acknowledge` before `kix deploy`: {}.",
            remaining[0]
        ),
        n => println!(
            "Acknowledged {acked} in kix-upgrade.json. {n} data migrations still require `--acknowledge` before `kix deploy`: {}.",
            out::list(&remaining)
        ),
    }
    Ok(())
}

/// Refuse a deploy of `cluster` while `kix-upgrade.json` in `dir` lists a
/// change to stored data that no one has acknowledged.
pub fn check_deploy(dir: &Path, cluster: &str) -> Result<()> {
    let Some(blocked) = Unacknowledged::of(dir, cluster)? else {
        return Ok(());
    };
    eprintln!("{}", blocked.refusal());
    Err(Stopped(Exit::Failure).into())
}

/// The data migrations in `kix-upgrade.json` that hold back a deploy of one
/// cluster until someone acknowledges them. `kix deploy` refuses on them,
/// and `kix plan` says that it would.
#[derive(Debug)]
pub struct Unacknowledged {
    to: String,
    open: Vec<DataChange>,
}

impl Unacknowledged {
    /// Return the data migrations in `kix-upgrade.json` in `dir` that hold
    /// back a deploy of `cluster`, or `None` when there are none. An upgrade
    /// that built only some clusters holds back only those.
    pub fn of(dir: &Path, cluster: &str) -> Result<Option<Unacknowledged>> {
        let Some(state) = UpgradeState::read(dir).map_err(|e| miette!("{e}"))? else {
            return Ok(None);
        };
        if state
            .clusters
            .as_ref()
            .is_some_and(|built| !built.iter().any(|c| c == cluster))
        {
            return Ok(None);
        }
        let open: Vec<DataChange> = state.unacknowledged().into_iter().cloned().collect();
        Ok((!open.is_empty()).then_some(Unacknowledged { to: state.to, open }))
    }

    fn what(&self) -> &'static str {
        if self.open.len() == 1 {
            "an unacknowledged data migration"
        } else {
            "unacknowledged data migrations"
        }
    }

    fn these(&self) -> &'static str {
        if self.open.len() == 1 {
            "this migration"
        } else {
            "these migrations"
        }
    }

    fn command(&self) -> String {
        let refs: Vec<&str> = self.open.iter().map(|d| d.reference.as_str()).collect();
        format!("kix upgrade --acknowledge {}", refs.join(" "))
    }

    /// Return each migration with its release and note, a blank line
    /// before each.
    fn changes(&self) -> String {
        let mut text = String::new();
        for d in &self.open {
            text.push('\n');
            text.push_str(&format!(
                "  [{}] ({}, moves stored data):\n",
                d.reference, d.release
            ));
            for line in out::wrap("    ", 4, &d.body) {
                text.push_str(&format!("{line}\n"));
            }
        }
        text
    }

    fn refusal(&self) -> String {
        format!(
            "Deploy blocked: upgrade to Kix {} includes {}.\nNo clusters were contacted.\n{}\nNext: once you are ready for {}, run:\n  {}\nThen run `kix deploy` again.",
            self.to,
            self.what(),
            self.changes(),
            self.these(),
            self.command()
        )
    }

    /// Return the text `kix plan` prints to say that `kix deploy` would
    /// refuse, starting with a blank line.
    pub fn plan_text(&self) -> String {
        let first = format!(
            "The deploy would stop before contacting the cluster, because the upgrade to Kix {} includes {}.",
            self.to,
            self.what()
        );
        format!(
            "\n{}\n{}\nNext: once you are ready for {}, run this before `kix deploy`:\n  {}\n",
            crate::output::red(&first),
            self.changes(),
            self.these(),
            self.command()
        )
    }

    /// Return the section `kix plan -o markdown` adds to say that
    /// `kix deploy` would refuse.
    pub fn plan_markdown(&self) -> String {
        let mut text = format!(
            "#### :x: The deploy would stop before contacting the cluster\n\nThe upgrade to Kix {} includes {}:\n\n",
            self.to,
            self.what()
        );
        for d in &self.open {
            text.push_str(&format!(
                "- `{}` ({}, moves stored data): {}\n",
                d.reference,
                d.release,
                d.body.split_whitespace().collect::<Vec<_>>().join(" ")
            ));
        }
        text.push_str(&format!(
            "\nOnce you are ready for {}, run `{}` before `kix deploy`.\n\n",
            self.these(),
            self.command()
        ));
        text
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn blocked(refs: &[&str]) -> Unacknowledged {
        Unacknowledged {
            to: "0.13.0".into(),
            open: refs
                .iter()
                .map(|r| DataChange {
                    reference: (*r).into(),
                    release: "0.11.0".into(),
                    body: "`valkey` 9.2.1 keeps its data in a new volume.".into(),
                })
                .collect(),
        }
    }

    #[test]
    fn a_plan_names_the_migration_and_the_command_that_acknowledges_it() {
        assert_eq!(
            blocked(&["bump-valkey-9.2.1"]).plan_text(),
            "\n\
             The deploy would stop before contacting the cluster, because the upgrade to Kix 0.13.0 includes an unacknowledged data migration.\n\
             \n  [bump-valkey-9.2.1] (0.11.0, moves stored data):\n    `valkey` 9.2.1 keeps its data in a new volume.\n\
             \n\
             Next: once you are ready for this migration, run this before `kix deploy`:\n  kix upgrade --acknowledge bump-valkey-9.2.1\n"
        );
    }

    #[test]
    fn a_markdown_plan_names_every_migration() {
        let text = blocked(&["a", "b"]).plan_markdown();
        assert!(
            text.starts_with(
                "#### :x: The deploy would stop before contacting the cluster\n\nThe upgrade to Kix 0.13.0 includes unacknowledged data migrations:\n\n- `a` (0.11.0, moves stored data):"
            ),
            "{text}"
        );
        assert!(
            text.contains("Once you are ready for these migrations, run `kix upgrade --acknowledge a b` before `kix deploy`."),
            "{text}"
        );
    }

    #[test]
    fn only_the_clusters_the_upgrade_built_are_held_back() {
        let dir = tempfile::tempdir().unwrap();
        let state = UpgradeState {
            schema: super::super::state::SCHEMA.into(),
            from: "0.12.0".into(),
            to: "0.13.0".into(),
            requested: None,
            input: None,
            cluster: None,
            clusters: Some(vec!["east".into()]),
            status: super::super::state::Status::NeedsPerson,
            steps: Vec::new(),
            records: Default::default(),
            data_changes: blocked(&["move-data"]).open,
            acknowledged: Vec::new(),
            sensitive_changes: 0,
            cli_hits: Vec::new(),
            before: "before".into(),
            package_ids_in_use: None,
        };
        state.write(dir.path()).unwrap();
        assert!(Unacknowledged::of(dir.path(), "east").unwrap().is_some());
        assert!(Unacknowledged::of(dir.path(), "west").unwrap().is_none());
        let mut acked = state;
        acked.acknowledged.push("move-data".into());
        acked.write(dir.path()).unwrap();
        assert!(Unacknowledged::of(dir.path(), "east").unwrap().is_none());
    }
}
