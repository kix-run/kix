//! Arguments of the commands that build or evaluate a cluster without changing
//! it: `build`, `check`, `graph`, `bundle`, `export`, and `list`.

use clap::Subcommand;

#[derive(clap::Args)]
pub struct BuildArgs {
    /// Cluster name
    pub cluster: String,
}

#[derive(clap::Args)]
pub struct CheckArgs {
    /// Cluster to validate
    pub cluster: String,

    /// Exit 1 when a finding at this level or above is reported
    ///
    /// Counts scorecard findings, the Kix library's warnings, and SOPS file
    /// findings. An accepted finding never counts. The levels themselves are
    /// set in the cluster definition.
    #[arg(long, value_name = "LEVEL", value_enum, default_value = "error")]
    pub fail_on: FailOn,
}

/// The lowest level of finding that makes `kix check` exit 1.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, clap::ValueEnum)]
pub enum FailOn {
    Info,
    Warning,
    Error,
}

impl FailOn {
    /// Return the value a user types after `--fail-on`.
    pub fn name(self) -> &'static str {
        match self {
            FailOn::Info => "info",
            FailOn::Warning => "warning",
            FailOn::Error => "error",
        }
    }

    /// Return whether a finding at `severity` reaches this level. A
    /// severity Kix does not know counts as a warning.
    pub fn reached_by(self, severity: &str) -> bool {
        let level = match severity {
            "error" => FailOn::Error,
            "info" => FailOn::Info,
            _ => FailOn::Warning,
        };
        level >= self
    }
}

#[derive(clap::Args)]
pub struct GraphArgs {
    /// Cluster name
    pub cluster: String,

    /// Read the target build from a `.kixbundle` file instead of evaluating
    #[arg(long, value_name = "FILE")]
    pub bundle: Option<std::path::PathBuf>,
}

#[derive(clap::Args)]
pub struct BundleArgs {
    /// Cluster name
    pub cluster: String,

    /// Output path for the bundle [default: <CLUSTER>.kixbundle]
    // Preserve literal `<CLUSTER>` placeholder for clap `--help` output.
    #[allow(rustdoc::invalid_html_tags)]
    #[arg(long, value_name = "FILE")]
    pub out: Option<std::path::PathBuf>,
}

#[derive(clap::Args)]
pub struct ListResourcesArgs {
    /// Cluster name
    pub cluster: String,
}

#[derive(clap::Args)]
pub struct ListImagesArgs {
    /// Cluster name
    pub cluster: String,

    /// Show which resources reference each image
    #[arg(long)]
    pub sources: bool,
}

#[derive(clap::Args)]
pub struct ListImageOptionsArgs {
    /// Cluster name
    pub cluster: String,
}

#[derive(clap::Args)]
pub struct ExportArgs {
    /// Cluster name
    pub cluster: String,

    /// Output directory (nested: `<out>/<namespace>/<Kind>-<name>.yaml`)
    #[arg(long, default_value = "./kix-export")]
    pub out: String,

    /// Keep Kix's `kix.run/*` annotations and its own records (`Activation`,
    /// `PackageInstance`), for audit evidence. Without it, the export is plain
    /// Kubernetes YAML for `kubectl apply`, Flux, or Argo CD.
    #[arg(long)]
    pub with_kix_metadata: bool,

    /// Overwrite an existing output directory
    #[arg(long)]
    pub force: bool,
}

#[derive(clap::Args)]
pub struct ListArgs {
    #[command(subcommand)]
    pub command: ListCommand,
}

#[derive(Subcommand)]
pub enum ListCommand {
    /// Available clusters in this project
    Clusters,

    /// Available packages, with what a cluster installs when one is given
    Packages(ListPackagesArgs),

    /// Summarize a cluster's rendered resources by namespace and kind
    Resources(ListResourcesArgs),

    /// List all container images in a cluster's build (for airgap preloading)
    Images(ListImagesArgs),

    /// List each instance's image options, what sets them, and their defaults
    ImageOptions(ListImageOptionsArgs),
}

#[derive(clap::Args)]
pub struct ListPackagesArgs {
    /// Show the packages of this cluster, with what it installs
    pub cluster: Option<String>,
}
