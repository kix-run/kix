//! Arguments of the commands that manage the project and Kix itself:
//! `upgrade`, `self`, and `completions`.

use clap::Subcommand;
use clap_complete::Shell;

#[derive(clap::Args)]
pub struct UpgradeArgs {
    /// What to move, in a project whose kix.toml has a [versions] table: an
    /// input of flake.nix that holds a version of Kix, such as kix-stable,
    /// or a cluster. An input moves to a newer release. A cluster moves to
    /// the input `--to` names. With no name, the input `kix` moves
    #[arg(value_name = "NAME")]
    pub name: Option<String>,

    /// The version to move to: an exact version such as 0.12.1, a prerelease
    /// named in full such as 0.12.0-rc.1, a minor such as 0.12 (its newest
    /// patch), or `latest`. The version the project is on already changes
    /// nothing. An input other than `kix` moves to the version `kix` is on
    /// when this is left out. When NAME is a cluster, this is the input the
    /// cluster moves to, and `kix` when left out
    #[arg(long, value_name = "VERSION")]
    pub to: Option<String>,

    /// Print the target version and the release notes in the range, marking
    /// the notes that name a package the clusters use, and change nothing
    #[arg(long)]
    pub dry_run: bool,

    /// Acknowledge a data migration by its id or name so `kix deploy` goes ahead, and
    /// do nothing else
    #[arg(long, value_name = "ID", num_args = 1.., conflicts_with_all = ["to", "dry_run"])]
    pub acknowledge: Vec<String>,
}

/// Install, list, and remove versions of Kix.
#[derive(Subcommand)]
pub enum SelfCommand {
    /// Install a version of Kix
    ///
    /// Takes a minor such as 0.8, which installs its newest patch, or an
    /// exact version such as 0.8.3. Kix checks the release's signature and
    /// SHA-256 before it unpacks anything. When the version is installed
    /// already, Kix checks it as `kix self verify` does and fails when it
    /// differs from its release.
    Install {
        /// The version to install, such as 0.8 or 0.8.3
        version: String,

        /// Download the version again and replace the installed copy
        #[arg(long)]
        reinstall: bool,
    },

    /// Check that installed versions match their signed releases
    ///
    /// Checks every file of each version against the release archive Kix
    /// kept when it installed the version, and that archive against the
    /// release's signed SHA256SUMS. Exits with status 1 when a version
    /// differs from its release or cannot be checked.
    Verify {
        /// The versions to check, such as 0.8.3. All installed versions when
        /// left out
        versions: Vec<String>,
    },

    /// List the installed versions, newest first
    ///
    /// Marks the running version with `*` and the one `kix` on PATH runs.
    List,

    /// Remove all but the newest installed versions
    ///
    /// Always keeps the running version and the one `kix` on PATH runs.
    Prune {
        /// How many of the newest versions to keep
        #[arg(long, default_value_t = 2)]
        keep: usize,

        /// Show what would be removed without removing it
        #[arg(long)]
        dry_run: bool,
    },

    /// Install the newest release and point ~/.local/bin/kix at it
    ///
    /// Works when the install script installed this Kix. Otherwise it says
    /// how to upgrade Kix the way it was installed.
    Upgrade {
        /// Show the release it would install without installing it
        #[arg(long)]
        dry_run: bool,
    },
}

#[derive(clap::Args)]
pub struct CompletionsArgs {
    /// Shell to generate completions for
    pub shell: Shell,
}
