use std::io::{ErrorKind, Write};

use clap_complete::generate;
use miette::{IntoDiagnostic, Result};

use crate::cli::{CompletionsArgs, GlobalArgs};

pub fn run(args: &CompletionsArgs, _global: &GlobalArgs) -> Result<()> {
    let mut cmd = visible_only(crate::cli::command());
    // `generate` panics when a write fails, so write into memory first and
    // treat a closed pipe, as in `kix completions bash | head`, as success.
    let mut script = Vec::new();
    generate(args.shell, &mut cmd, "kix", &mut script);
    match std::io::stdout().lock().write_all(&script) {
        Err(e) if e.kind() == ErrorKind::BrokenPipe => Ok(()),
        other => other.into_diagnostic(),
    }
}

/// Return a copy of `cmd` without its hidden flags and commands.
///
/// clap_complete's generators offer hidden arguments too. Kix hides the
/// global flags a command does not read, and the stubs that refuse removed
/// commands and flags, so the script must not offer them.
fn visible_only(mut cmd: clap::Command) -> clap::Command {
    // Building propagates the global flags into each subcommand, so the copy
    // can list every flag where it applies and mark none of them global.
    cmd.build();
    prune(&cmd)
}

fn prune(cmd: &clap::Command) -> clap::Command {
    let mut out = clap::Command::new(leak(cmd.get_name()))
        .disable_help_flag(true)
        .disable_version_flag(true)
        .disable_help_subcommand(true)
        .visible_aliases(cmd.get_visible_aliases().map(leak))
        .args(
            cmd.get_arguments()
                .filter(|a| !a.is_hide_set())
                .map(|a| a.clone().global(false)),
        )
        .subcommands(
            cmd.get_subcommands()
                .filter(|sc| !sc.is_hide_set())
                .map(prune),
        );
    if let Some(about) = cmd.get_about() {
        out = out.about(about.clone());
    }
    if let Some(version) = cmd.get_version() {
        out = out.version(leak(version));
    }
    if let Some(version) = cmd.get_long_version() {
        out = out.long_version(leak(version));
    }
    out
}

/// Return `s` as a `&'static str`, which clap needs for names without its
/// `string` feature. The process prints one script and exits, so the leak
/// stays small.
fn leak(s: &str) -> &'static str {
    Box::leak(s.to_string().into_boxed_str())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn script(shell: clap_complete::Shell) -> String {
        let mut cmd = visible_only(crate::cli::command());
        let mut out = Vec::new();
        generate(shell, &mut cmd, "kix", &mut out);
        String::from_utf8(out).unwrap()
    }

    #[test]
    fn completions_offer_only_the_flags_a_command_reads() {
        let fish = script(clap_complete::Shell::Fish);
        let lines = |sub: &str| -> Vec<String> {
            fish.lines()
                .filter(|l| l.contains(&format!("__fish_kix_using_subcommand {sub}\"")))
                .map(str::to_string)
                .collect()
        };
        let completions = lines("completions");
        assert!(!completions.is_empty(), "{fish}");
        assert!(!completions.iter().any(|l| l.contains("-l context")));
        assert!(!completions.iter().any(|l| l.contains("-l flake")));
        assert!(completions.iter().any(|l| l.contains("-l quiet")));
        let deploy = lines("deploy");
        assert!(
            deploy.iter().any(|l| l.contains("-l context")),
            "{deploy:?}"
        );
    }

    #[test]
    fn every_shell_script_generates() {
        for shell in [
            clap_complete::Shell::Bash,
            clap_complete::Shell::Zsh,
            clap_complete::Shell::Fish,
        ] {
            assert!(!script(shell).is_empty());
        }
    }
}
