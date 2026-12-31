//! `kix list image-options`: the image options of a cluster's instances and
//! what sets each one.

use kix::eval::image_sources::{Comparison, ImageSource, ImageSources};
use miette::Result;

use crate::cli::ListImageOptionsArgs;
use crate::commands::CommandContext;
use crate::output::{self, CommandResponse};

/// The image options of a cluster, in the form of `kix-image-sources.json`.
#[derive(serde::Serialize, schemars::JsonSchema)]
#[serde(transparent)]
pub(crate) struct ImageOptionsResponse {
    sources: ImageSources,
}

impl CommandResponse for ImageOptionsResponse {
    fn text(&self) -> String {
        if self.sources.images.is_empty() {
            return "No image options found.\n".to_string();
        }
        let mut table = comfy_table::Table::new();
        table.load_preset(comfy_table::presets::NOTHING);
        table.set_header(["INSTANCE", "OPTION", "IMAGE", "SET BY", "DEFAULT"]);
        for image in &self.sources.images {
            table.add_row([
                format!("{}/{}", image.namespace, image.instance),
                image.option.clone(),
                format!("{}:{}", image.repository, image.tag),
                set_by(image),
                default_of(image),
            ]);
        }
        format!("{table}\n")
    }
}

/// Return what sets an image option, with the place to change it.
fn set_by(image: &ImageSource) -> String {
    let what = match image.origin.as_str() {
        "package_default" => "package",
        "nix_built" => "Nix build",
        other => other,
    };
    match (&image.dependency, &image.file, image.line) {
        (Some(dependency), _, _) => format!("{what} by {dependency}"),
        (None, Some(file), Some(line)) => format!("{what} ({file}:{line})"),
        (None, Some(file), None) => format!("{what} ({file})"),
        (None, None, _) => what.to_string(),
    }
}

/// Return the image the option falls back to, or `-` when that is the image
/// in use or there is none. The repository is left out when it is the same.
fn default_of(image: &ImageSource) -> String {
    match &image.default {
        None => "-".to_string(),
        Some(d) if d.repository != image.repository => format!("{}:{}", d.repository, d.tag),
        Some(d) if d.tag == image.tag && d.digest == image.digest => "-".to_string(),
        Some(d) => match image.compared_to_default {
            Some(Comparison::Older) => format!("{} (newer)", d.tag),
            Some(Comparison::Newer) => format!("{} (older)", d.tag),
            Some(Comparison::Same) => format!("{} (another digest)", d.tag),
            None => d.tag.clone(),
        },
    }
}

pub fn run(args: &ListImageOptionsArgs, ctx: &mut CommandContext) -> Result<()> {
    let sources = ctx.or_suggest_cluster(&args.cluster, |e, name| e.list_image_options(name))?;
    output::result(&ImageOptionsResponse { sources })
}

#[cfg(test)]
mod tests {
    use super::*;
    use kix::eval::image_sources::ImageReference;

    fn image(tag: &str, default: (&str, &str), compared: Option<Comparison>) -> ImageSource {
        ImageSource {
            namespace: "monitoring".into(),
            instance: "grafana".into(),
            option: "image".into(),
            repository: "docker.io/grafana/grafana".into(),
            tag: tag.into(),
            digest: None,
            origin: "pin".into(),
            pin: None,
            dependency: None,
            file: Some("pins.json".into()),
            line: None,
            default: Some(ImageReference {
                repository: default.0.into(),
                tag: default.1.into(),
                digest: None,
            }),
            compared_to_default: compared,
        }
    }

    #[test]
    fn the_default_is_shown_when_it_is_another_image() {
        let grafana = "docker.io/grafana/grafana";
        let shown = |i: ImageSource| default_of(&i);
        let older = Some(Comparison::Older);
        assert_eq!(
            shown(image("13.1.3", (grafana, "13.2.0"), older)),
            "13.2.0 (newer)"
        );
        assert_eq!(shown(image("main", (grafana, "13.2.0"), None)), "13.2.0");
        assert_eq!(
            shown(image("13.2.0", (grafana, "13.2.0"), Some(Comparison::Same))),
            "-"
        );
        assert_eq!(
            shown(image(
                "13.2.0",
                ("mirror.example.com/grafana", "13.2.0"),
                None
            )),
            "mirror.example.com/grafana:13.2.0"
        );
    }
}
