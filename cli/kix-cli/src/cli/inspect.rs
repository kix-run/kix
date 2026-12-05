//! Arguments of `kix inspect`.

use std::path::PathBuf;

/// Arguments of `kix inspect`.
#[derive(clap::Args)]
pub struct InspectArgs {
    /// The plan file (`.kixplan`) or bundle (`.kixbundle`) to read
    pub file: PathBuf,

    #[command(flatten)]
    pub part: InspectPart,
}

/// The one part of the file `kix inspect` prints or writes, instead of the
/// summary.
#[derive(clap::Args, Debug, Default)]
#[group(multiple = false)]
pub struct InspectPart {
    /// Print the plan that a plan file holds
    #[arg(long)]
    pub plan: bool,

    /// Print the dependency graph of the new build, as `kix graph -o json`
    /// prints it
    #[arg(long)]
    pub graph: bool,

    /// Print the account of the build's source that a bundle holds
    #[arg(long)]
    pub receipt: bool,

    /// Print the Kix library's warnings for the build that a bundle holds
    #[arg(long)]
    pub warnings: bool,

    /// Print one object's manifests, by its id, such as
    /// `Deployment.apps/web@shop`. From a plan file, the old and new
    /// manifest. From a bundle, the manifest in the build.
    #[arg(long, value_name = "ID")]
    pub object: Option<String>,

    /// Write the header and every file to DIR, which must be empty or not
    /// exist. Writes nothing when a check fails.
    #[arg(long, value_name = "DIR")]
    pub unpack: Option<PathBuf>,
}

impl InspectPart {
    /// Return whether no flag asks for a part, so the command prints the
    /// summary.
    pub fn is_summary(&self) -> bool {
        !self.is_section() && self.unpack.is_none()
    }

    /// Return whether a flag asks for one part as JSON or YAML.
    pub fn is_section(&self) -> bool {
        self.plan || self.graph || self.receipt || self.warnings || self.object.is_some()
    }
}
