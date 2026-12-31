//! Where each image option of a cluster gets its value, as the library's
//! `imageSources` gives it. Every build also writes it as
//! `kix-image-sources.json`.

use serde::{Deserialize, Serialize};

/// The image options of one cluster.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ImageSources {
    /// The version of this document.
    pub version: u64,
    /// The name of the cluster.
    pub cluster: String,
    /// The cluster's pin file, relative to the flake, or null when it has
    /// none or `pinsFileUnknown` says why Kix cannot name it.
    pub pins_file: Option<String>,
    /// Why Kix cannot name the cluster's pin file: `flake_unknown` or
    /// `outside_flake`.
    pub pins_file_unknown: Option<String>,
    /// Every image option of every active instance.
    pub images: Vec<ImageSource>,
}

/// One image option of an instance.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub struct ImageSource {
    pub namespace: String,
    pub instance: String,
    /// The option's path in the instance's config, such as `sidecar.image`.
    pub option: String,
    pub repository: String,
    pub tag: String,
    pub digest: Option<String>,
    /// What set the value: `pin`, `package_default`, `injected`,
    /// `nix_built`, or `code`.
    pub origin: String,
    /// The entry of the pin file, when `origin` is `pin`.
    pub pin: Option<PinEntry>,
    /// The instance that injected the value, as `<namespace>/<instance>`,
    /// when `origin` is `injected`.
    pub dependency: Option<String>,
    /// The file that sets the value, relative to the flake, when Kix knows
    /// it.
    pub file: Option<String>,
    pub line: Option<u64>,
    /// The image the option has without the instance's pins, or the
    /// package's default for a value that code sets. Null when there is
    /// none.
    pub default: Option<ImageReference>,
    /// How the version in `tag` compares with the one in the default's tag.
    /// Null when Kix cannot compare them, such as for another repository or
    /// a tag that names no version.
    pub compared_to_default: Option<Comparison>,
}

/// An entry of a pin file.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema)]
pub struct PinEntry {
    /// The map that holds the entry: `images` or `instances`.
    pub map: String,
    pub key: String,
}

/// An image, as an image option names it.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema)]
pub struct ImageReference {
    pub repository: String,
    pub tag: String,
    pub digest: Option<String>,
}

/// How one version compares with another.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, schemars::JsonSchema)]
#[serde(rename_all = "camelCase")]
pub enum Comparison {
    Older,
    Same,
    Newer,
}
