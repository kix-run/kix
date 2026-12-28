//! Refuse commands and flags that a release removed or renamed.
//!
//! A removed command or flag keeps working for at least one minor release as
//! a refusal: Kix prints what replaces it and the id of the change record
//! that removed it, and exits with status 1. To remove one, add it to
//! [`COMMANDS`] or [`FLAGS`]. `cli::command` registers each as a hidden stub,
//! so clap still parses it, `kix <old command>` does not go looking for a
//! plugin, and `--help` does not list it.

use clap::parser::ValueSource;
use clap::{Arg, ArgAction, ArgMatches};

/// Commands that a release removed.
pub const COMMANDS: &[RemovedCommand] = &[];

/// Flags that a release removed from a command.
pub const FLAGS: &[RemovedFlag] = &[RemovedFlag {
    command: "upgrade",
    long: "acknowledge",
    max_values: usize::MAX,
    removed: Removed {
        old: "kix upgrade --acknowledge",
        new: "kix plan",
        id: "K1868",
        note: "Delete the old command from scripts and CI jobs. `kix deploy` no longer waits for an acknowledgement, and the plan warns when a deploy may move stored data to a newer version.",
    },
}];

/// What a user typed that no longer works, and what to type instead.
#[derive(Debug, PartialEq, Eq)]
pub struct Removed {
    /// The old form as the user would type it, such as `kix gc --hard`.
    pub old: &'static str,
    /// The form that replaces it, such as `kix gc --full-scan`. Every removal
    /// names one, because the refusal must tell the user what to type
    /// instead. Kix puts its own version in place of [`RUNNING`].
    pub new: &'static str,
    /// The id of the change record that removed it, such as `K1234`.
    pub id: &'static str,
    /// A sentence to add after the replacement, or "".
    pub note: &'static str,
}

/// A removed command, such as `kix health` or `kix self update`.
#[derive(Debug)]
pub struct RemovedCommand {
    /// The command path, such as `health` or `self update`.
    pub name: &'static str,
    pub removed: Removed,
}

/// A removed flag of one command.
#[derive(Debug)]
pub struct RemovedFlag {
    /// The command path that took the flag, such as `gc` or
    /// `compliance audit`.
    pub command: &'static str,
    /// The long name without dashes, such as `hard`.
    pub long: &'static str,
    /// The most values the flag took after its name: 0 for a switch, and
    /// `usize::MAX` for a list. The stub takes as many, so that they are not
    /// read as positional arguments.
    pub max_values: usize,
    pub removed: Removed,
}

/// The text in [`Removed::new`] that stands for the version of the running
/// Kix.
pub const RUNNING: &str = "{running}";

impl Removed {
    /// Return the line that says what was removed, with the change record's
    /// id.
    fn headline(&self) -> String {
        format!("[{}] `{}` was removed.", self.id, self.old)
    }

    /// Return what to type instead, followed by the note when there is one.
    fn advice(&self) -> String {
        let new = self
            .new
            .replace(RUNNING, &kix::version::running().release());
        let advice = format!("Use `{new}` instead.");
        if self.note.is_empty() {
            advice
        } else {
            format!("{advice} {}", self.note)
        }
    }

    /// Return the refusal as one line, for tests that quote it.
    #[cfg(test)]
    pub fn message(&self) -> String {
        format!("{} {}", self.headline(), self.advice())
    }

    /// Return the error for a command line Kix no longer accepts. It prints
    /// like other refusals of what the user typed, with the advice under
    /// `help:`.
    pub fn refusal(&self) -> miette::Report {
        miette::miette!(help = self.advice(), "{}", self.headline())
    }
}

/// Add a hidden stub to `cmd` for each command in `commands` and each flag in
/// `flags`.
pub fn register(
    mut cmd: clap::Command,
    commands: &[RemovedCommand],
    flags: &[RemovedFlag],
) -> clap::Command {
    for c in commands {
        let words: Vec<&'static str> = c.name.split(' ').collect();
        cmd = add_command(cmd, &words);
    }
    for f in flags {
        let words: Vec<&str> = f.command.split(' ').collect();
        cmd = add_flag(cmd, &words, f);
    }
    cmd
}

fn add_command(cmd: clap::Command, path: &[&'static str]) -> clap::Command {
    match path {
        [] => cmd,
        [name] => cmd.subcommand(
            clap::Command::new(*name)
                .hide(true)
                .disable_help_flag(true)
                .arg(
                    Arg::new("args")
                        .num_args(0..)
                        .trailing_var_arg(true)
                        .allow_hyphen_values(true),
                ),
        ),
        [word, rest @ ..] => cmd.mut_subcommands(|sc| {
            if sc.get_name() == *word {
                // A stub below a command that takes required arguments, such
                // as `snapshot save`, must parse without them.
                let takes_arguments = sc.get_arguments().any(|a| a.is_required_set());
                add_command(sc.subcommand_negates_reqs(takes_arguments), rest)
            } else {
                sc
            }
        }),
    }
}

fn add_flag(cmd: clap::Command, path: &[&str], flag: &RemovedFlag) -> clap::Command {
    match path.split_first() {
        // `mut_subcommand` would move the command to the end of the list,
        // which reorders completions and the CLI surface snapshot.
        Some((word, rest)) => cmd.mut_subcommands(|sc| {
            if sc.get_name() == *word {
                add_flag(sc, rest, flag)
            } else {
                sc
            }
        }),
        None => {
            let arg = Arg::new(flag_id(flag)).long(flag.long).hide(true);
            cmd.arg(match flag.max_values {
                0 => arg.action(ArgAction::SetTrue),
                1 => arg.action(ArgAction::Set),
                _ => arg.action(ArgAction::Append).num_args(1..),
            })
        }
    }
}

/// Return the id of a flag's stub, which differs from the id of any live
/// argument.
fn flag_id(flag: &RemovedFlag) -> &'static str {
    // clap ids are `&'static str` without its `string` feature. The process
    // builds the command line a handful of times, so the leak stays small.
    Box::leak(format!("removed-{}", flag.long).into_boxed_str())
}

/// Return the removed command or flag that `matches` uses, if any.
pub fn find<'a>(
    matches: &ArgMatches,
    commands: &'a [RemovedCommand],
    flags: &'a [RemovedFlag],
) -> Option<&'a Removed> {
    let used = |path: &str| {
        let mut m = matches;
        for word in path.split(' ') {
            m = m.subcommand_matches(word)?;
        }
        Some(m)
    };
    if let Some(c) = commands.iter().find(|c| used(c.name).is_some()) {
        return Some(&c.removed);
    }
    flags.iter().find_map(|f| {
        let m = used(f.command)?;
        (m.value_source(flag_id(f)) == Some(ValueSource::CommandLine)).then_some(&f.removed)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::FromArgMatches;

    const COMMANDS: &[RemovedCommand] = &[RemovedCommand {
        name: "lint",
        removed: Removed {
            old: "kix lint",
            new: "kix check",
            id: "K9001",
            note: "",
        },
    }];

    const FLAGS: &[RemovedFlag] = &[
        RemovedFlag {
            command: "gc",
            long: "everything",
            max_values: 0,
            removed: Removed {
                old: "kix gc --everything",
                new: "kix gc --full-scan",
                id: "K9002",
                note: "",
            },
        },
        RemovedFlag {
            command: "compliance audit",
            long: "dir",
            max_values: 1,
            removed: Removed {
                old: "kix compliance audit --dir",
                new: "kix compliance audit --out",
                id: "K9003",
                note: "",
            },
        },
    ];

    fn command() -> clap::Command {
        register(crate::cli::live_command(), COMMANDS, FLAGS)
    }

    fn found(args: &[&str]) -> Option<&'static str> {
        let matches = command().try_get_matches_from(args).expect("parses");
        find(&matches, COMMANDS, FLAGS).map(|r| r.id)
    }

    #[test]
    fn the_refusal_names_the_replacement_and_the_change_record() {
        let message = FLAGS[0].removed.message();
        assert!(message.starts_with("[K9002] "), "{message}");
        assert!(message.contains("`kix gc --full-scan`"), "{message}");
        let refusal = FLAGS[0].removed.refusal();
        assert_eq!(
            refusal.to_string(),
            "[K9002] `kix gc --everything` was removed."
        );
        assert!(
            refusal
                .help()
                .is_some_and(|h| h.to_string().contains("`kix gc --full-scan`")),
            "{refusal:?}"
        );
    }

    /// Without the stub, clap would hand `kix lint` to the plugin lookup.
    #[test]
    fn a_removed_command_is_refused_before_the_plugin_lookup() {
        assert_eq!(found(&["kix", "lint", "c", "--help"]), Some("K9001"));
        assert_eq!(found(&["kix", "-q", "lint"]), Some("K9001"));
        assert_eq!(found(&["kix", "status", "c"]), None);
    }

    #[test]
    fn a_removed_flag_is_found_on_its_command() {
        assert_eq!(found(&["kix", "gc", "c", "--everything"]), Some("K9002"));
        assert_eq!(found(&["kix", "gc", "c"]), None);
        assert_eq!(
            found(&["kix", "compliance", "audit", "--dir", "out", "c"]),
            Some("K9003")
        );
    }

    /// The stub takes the old flag's value, so the positional argument still
    /// parses and the command line reaches the refusal.
    #[test]
    fn a_removed_flag_keeps_its_value_away_from_positionals() {
        let matches = command()
            .try_get_matches_from(["kix", "compliance", "audit", "--dir", "out", "c"])
            .expect("parses");
        let cli = crate::cli::Cli::from_arg_matches(&matches).expect("converts");
        let crate::cli::Command::Compliance(args) = cli.command else {
            panic!("not compliance");
        };
        let crate::cli::ComplianceCommand::Audit(audit) = args.command else {
            panic!("not audit");
        };
        assert_eq!(audit.cluster, "c");
    }

    #[test]
    fn stubs_stay_out_of_help() {
        let help = command().render_long_help().to_string();
        assert!(!help.contains("lint"), "{help}");
        let mut gc = command();
        let gc = gc.find_subcommand_mut("gc").expect("gc");
        assert!(!gc.render_long_help().to_string().contains("everything"));
    }

    /// A refusal must say what to type instead.
    #[test]
    fn every_real_removal_names_a_replacement() {
        let removals = super::COMMANDS
            .iter()
            .map(|c| &c.removed)
            .chain(super::FLAGS.iter().map(|f| &f.removed));
        for r in removals {
            assert!(!r.new.trim().is_empty(), "{} names no replacement", r.old);
        }
    }

    /// A stub must not shadow a live command or flag.
    #[test]
    fn the_real_stubs_do_not_shadow_live_commands() {
        let live = crate::cli::live_command();
        for c in super::COMMANDS {
            let mut cmd = Some(&live);
            for word in c.name.split(' ') {
                cmd = cmd.and_then(|cmd| cmd.find_subcommand(word));
            }
            assert!(cmd.is_none(), "{}", c.name);
        }
        register(live, super::COMMANDS, super::FLAGS).debug_assert();
    }
}
