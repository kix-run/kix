//! What an upgrade does with the instance pins in a project's pin files.
//!
//! A pin that is newer than its package gets an app a version Kix does not
//! have yet. Once the upgrade reaches a Kix with that version or a newer one,
//! the pin has no use, and would hold the app back from then on. The upgrade
//! removes it, unless `holdBack` gives a reason to stay. When none of an
//! instance's pins was ahead before the upgrade, they may be there for
//! another reason, so the upgrade stops for one that is older than its
//! package.
//!
//! The pins of one instance go together. An image without a pin of its own
//! can follow the tag of another image, so removing one of two pins could
//! give an app a tag that does not exist.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use kix::eval::image_sources::{Comparison, ImageReference, ImageSource, ImageSources};
use kix::pins::{Pin, PinFile, PinKey};
use kix::version::Version;
use kix::versions::Versions;
use miette::miette;
use serde::Serialize;

use super::EXIT_NEEDS_PERSON;
use super::halt::Flow;
use super::out;
use super::run::Run;
use super::state::Status;
use super::subject::release_of;
use super::subprocess::run_kix;

/// What the upgrade did with a pin.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, schemars::JsonSchema)]
#[serde(rename_all = "snake_case")]
pub enum PinResult {
    /// Kix has caught up with the pin, and removed it from the file.
    Removed,
    /// Kix has caught up with the pin, and left it because a pin of the
    /// instance gives a reason in `holdBack`.
    Held,
    /// Kix has caught up with the pin, and left it because it has not caught
    /// up with `other_pins`. The pins of one instance go together.
    Waiting,
    /// Kix has caught up with the pin, and left it because `other_clusters`,
    /// which the upgrade does not move, use the pin file or may use it. When
    /// the pin is older than `without_pins`, the upgrade stopped before the
    /// build.
    Shared,
    /// The pin is older than the image the instance would use without its
    /// pins, and gives no reason. The upgrade stopped before the build.
    NeedsReason,
}

/// A pin that Kix has caught up with, or that the upgrade stopped for.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, schemars::JsonSchema)]
pub struct PinReport {
    /// The clusters of the upgrade that use the pin.
    pub clusters: Vec<String>,
    /// The pin file, relative to the project.
    pub file: String,
    /// The instance, as `<namespace>/<instance>`.
    pub instance: String,
    /// The image option the pin sets.
    pub option: String,
    /// The pin as it was in the file.
    pub pin: Pin,
    /// The image the instance uses without its pins.
    pub without_pins: ImageReference,
    pub result: PinResult,
    /// The options of the instance's pins that Kix has not caught up with.
    /// Empty unless `result` is `waiting`.
    pub other_pins: Vec<String>,
    /// The clusters outside the upgrade that use the pin file or may use it.
    /// Empty unless `result` is `shared`.
    pub other_clusters: Vec<String>,
}

impl PinReport {
    /// Return true when the upgrade cannot go on before a person decides.
    fn stops(&self) -> bool {
        match self.result {
            PinResult::NeedsReason => true,
            PinResult::Shared => self.pin.tag != self.without_pins.tag,
            PinResult::Removed | PinResult::Held | PinResult::Waiting => false,
        }
    }

    /// Return the arguments of `kix pin` that name this pin.
    fn arguments(&self) -> String {
        let key = PinKey::Instance {
            instance: self.instance.clone(),
            option: self.option.clone(),
        };
        if self.file == "pins.json" {
            key.arguments()
        } else {
            format!("{} --pins-file {}", key.arguments(), self.file)
        }
    }
}

/// The image options of each cluster that could be listed.
type Listed = BTreeMap<String, ImageSources>;

/// An image that an instance pin sets in one cluster.
struct PinnedImage {
    cluster: String,
    image: ImageSource,
    /// Whether the pin was newer than the package before the upgrade.
    was_ahead: bool,
}

impl PinnedImage {
    fn is_older(&self) -> bool {
        self.image.compared_to_default == Some(Comparison::Older)
    }

    fn is_caught_up(&self) -> bool {
        self.is_older() || self.image.compared_to_default == Some(Comparison::Same)
    }
}

/// Return the images in `images` that the pin of `option` sets, one for each
/// cluster.
fn images_of<'a>(
    images: &'a [PinnedImage],
    option: &'a str,
) -> impl Iterator<Item = &'a PinnedImage> {
    images.iter().filter(move |i| i.image.option == option)
}

/// Return the images that instance pins set, by pin file and instance.
fn pinned_images(now: Listed, before: &Listed) -> BTreeMap<(String, String), Vec<PinnedImage>> {
    let mut pinned: BTreeMap<_, Vec<PinnedImage>> = BTreeMap::new();
    for (cluster, sources) in now {
        for image in sources.images {
            let (Some(file), Some(pin)) = (&image.file, &image.pin) else {
                continue;
            };
            if pin.map != "instances" {
                continue;
            }
            let was_ahead = before.get(&cluster).is_some_and(|sources| {
                sources.images.iter().any(|b| {
                    b.pin == image.pin
                        && (&b.option, &b.repository, &b.tag)
                            == (&image.option, &image.repository, &image.tag)
                        && b.compared_to_default == Some(Comparison::Newer)
                })
            });
            pinned
                .entry((file.clone(), pin.key.clone()))
                .or_default()
                .push(PinnedImage {
                    cluster: cluster.clone(),
                    image,
                    was_ahead,
                });
        }
    }
    pinned
}

impl Run<'_> {
    /// Return the file that keeps how the pins stood before the upgrade.
    fn pins_before(&self) -> PathBuf {
        self.work.join("before-pins.json")
    }

    /// Keep how the pins of `clusters` stand with `kix`, the version the
    /// upgrade starts from. Without the file no pin counts as ahead, so the
    /// upgrade removes none.
    pub(super) fn save_pins(&self, kix: &Path, clusters: &[String]) {
        let file = self.pins_before();
        let _ = std::fs::remove_file(&file);
        let written = serde_json::to_vec(&self.image_options(kix, clusters))
            .map_err(std::io::Error::from)
            .and_then(|text| std::fs::write(&file, text));
        if let Err(e) = written {
            tracing::warn!(path = %file.display(), error = %e, "could not save the state of the image pins, so this upgrade removes none");
        }
    }

    /// Return the image options of `clusters` as `kix` lists them. The result
    /// leaves out a cluster that `kix` cannot list: Kix 0.16 and older have
    /// no such list, and a cluster may not evaluate, which its build reports.
    fn image_options(&self, kix: &Path, clusters: &[String]) -> Listed {
        let list = |cluster: &String| {
            let args = ["-o", "json", "list", "image-options", cluster];
            run_kix(kix, &self.dir, &args)
                .and_then(|text| serde_json::from_str(&text).map_err(|e| e.to_string()))
                .inspect_err(
                    |e| tracing::debug!(cluster, error = %e, "could not list image options"),
                )
                .ok()
        };
        clusters
            .iter()
            .filter_map(|c| Some((c.clone(), list(c)?)))
            .collect()
    }

    /// Return the clusters outside the upgrade of `clusters` that use the pin
    /// file `file`, or whose Kix cannot say.
    fn other_users(&mut self, file: &str, clusters: &[String]) -> Vec<String> {
        let Ok(Some(versions)) = Versions::read(&self.dir) else {
            return Vec::new();
        };
        let mut users = Vec::new();
        for input in versions.inputs() {
            for cluster in versions.clusters_of(input) {
                if clusters.contains(cluster) {
                    continue;
                }
                let kix = match release_of(&self.dir, input) {
                    Ok(Some(version)) => self.kix(&version).ok(),
                    _ => None,
                };
                let listed = kix.and_then(|kix| {
                    self.image_options(&kix, std::slice::from_ref(cluster))
                        .remove(cluster)
                });
                let uses = listed.is_none_or(|sources| match sources.pins_file {
                    Some(own) => own == file,
                    None => sources.pins_file_unknown.is_some(),
                });
                if uses {
                    users.push(cluster.clone());
                }
            }
        }
        users
    }

    /// Remove the pins that `version` has caught up with. Stop before the
    /// build when a pin is older than its package and a person has to decide.
    /// The project is on `version`, and `kix` is that version.
    pub(super) fn settle_pins(&mut self, kix: &Path, version: &Version) -> Flow<()> {
        self.pin_files_before.clear();
        // The build reports a project whose clusters cannot be listed.
        let Ok(clusters) = self.names(kix) else {
            return Ok(());
        };
        let before: Listed = std::fs::read(self.pins_before())
            .ok()
            .and_then(|text| serde_json::from_slice(&text).ok())
            .unwrap_or_default();

        let mut found = Vec::new();
        for ((file, instance), images) in pinned_images(self.image_options(kix, &clusters), &before)
        {
            // The build reports a pin file that Kix cannot read, and Kix does
            // not change one it did not write.
            let pins = match PinFile::read(&self.dir.join(&file)) {
                Ok(mut read) if read.managed => read.instances.remove(&instance),
                _ => None,
            };
            let pins = pins.unwrap_or_default();
            // A pin that sets no listed image cannot be compared.
            let other_pins: Vec<String> = pins
                .keys()
                .filter(|option| {
                    let mut set = images_of(&images, option).peekable();
                    set.peek().is_none() || !set.all(PinnedImage::is_caught_up)
                })
                .cloned()
                .collect();
            let was_ahead = images.iter().any(|i| i.was_ahead);
            let caught_up = was_ahead && other_pins.is_empty();
            let mut other_clusters = Vec::new();
            let result = if pins.values().any(|p| p.hold_back.is_some()) {
                if !caught_up {
                    continue;
                }
                PinResult::Held
            } else if caught_up {
                other_clusters = self.other_users(&file, &clusters);
                if other_clusters.is_empty() {
                    PinResult::Removed
                } else {
                    PinResult::Shared
                }
            } else if images.iter().any(PinnedImage::is_older) {
                PinResult::NeedsReason
            } else if was_ahead {
                PinResult::Waiting
            } else {
                continue;
            };
            for (option, pin) in pins {
                if result == PinResult::Waiting && other_pins.contains(&option) {
                    continue;
                }
                let images: Vec<&PinnedImage> = images_of(&images, &option)
                    .filter(|i| result != PinResult::NeedsReason || i.is_older())
                    .collect();
                let Some(without_pins) = images.first().and_then(|i| i.image.default.clone())
                else {
                    continue;
                };
                found.push(PinReport {
                    clusters: images.iter().map(|i| i.cluster.clone()).collect(),
                    file: file.clone(),
                    instance: instance.clone(),
                    option,
                    pin,
                    without_pins,
                    result,
                    other_pins: match result {
                        PinResult::Waiting => other_pins.clone(),
                        _ => Vec::new(),
                    },
                    other_clusters: other_clusters.clone(),
                });
            }
        }

        // Keep what an earlier step removed.
        self.report.pins.retain(|p| p.result == PinResult::Removed);
        let undecided: Vec<PinReport> = found.iter().filter(|p| p.stops()).cloned().collect();
        if !undecided.is_empty() {
            let message = stop_message(&undecided, version, &self.subject.command());
            self.report.pins.extend(undecided);
            return Err(self.stop(Status::EditNeeded, &message, EXIT_NEEDS_PERSON));
        }
        self.remove_pins(&found)?;
        for line in outcome_lines(&found, version) {
            tell!("{line}");
        }
        self.report.pins.extend(found);
        Ok(())
    }

    /// Remove the pins in `found` that have the result `Removed` from their
    /// files, and keep the text each file had.
    fn remove_pins(&mut self, found: &[PinReport]) -> Flow<()> {
        let mut files: BTreeMap<PathBuf, PinFile> = BTreeMap::new();
        for pin in found.iter().filter(|p| p.result == PinResult::Removed) {
            let path = self.dir.join(&pin.file);
            if !files.contains_key(&path) {
                let text = std::fs::read_to_string(&path)
                    .map_err(|e| miette!("could not read {}: {e}", path.display()))?;
                let file = PinFile::parse(&text, &path).map_err(|e| miette!("{e}"))?;
                self.pin_files_before.push((path.clone(), text));
                files.insert(path.clone(), file);
            }
            files
                .get_mut(&path)
                .expect("read above")
                .remove(&PinKey::Instance {
                    instance: pin.instance.clone(),
                    option: pin.option.clone(),
                });
        }
        for file in files.values() {
            file.write(false).map_err(|e| miette!("{e}"))?;
        }
        Ok(())
    }

    /// Put the pin files back as they were before the last step, so that the
    /// next step judges every pin again.
    pub(super) fn put_pins_back(&mut self) -> Flow<()> {
        for (path, text) in std::mem::take(&mut self.pin_files_before) {
            std::fs::write(&path, text)
                .map_err(|e| miette!("could not write {}: {e}", path.display()))?;
            let shown = path.strip_prefix(&self.dir).unwrap_or(&path);
            tell!("Put the removed pins back in {}.", shown.display());
        }
        self.report.pins.clear();
        Ok(())
    }
}

/// Return the lines that say which pins the upgrade removed, and which it left
/// and why.
fn outcome_lines(found: &[PinReport], version: &Version) -> Vec<String> {
    let version = version.release();
    let mut lines = Vec::new();
    let mut heading = String::new();
    for removed in [true, false] {
        for pin in found
            .iter()
            .filter(|p| (p.result == PinResult::Removed) == removed)
        {
            let next = if removed {
                format!(
                    "Removed pins from {}, because Kix {version} has caught up with them:",
                    pin.file
                )
            } else {
                format!(
                    "Left pins in {}, although Kix {version} has caught up with them:",
                    pin.file
                )
            };
            if next != heading {
                lines.push(next.clone());
                heading = next;
            }
            let (tag, unpinned) = (&pin.pin.tag, &pin.without_pins.tag);
            let versions = match (tag == unpinned, removed) {
                (true, _) => format!("{tag} (the same version)"),
                (false, true) => format!("{tag} -> {unpinned}"),
                (false, false) => format!("{tag} ({unpinned} without pins)"),
            };
            lines.push(format!("  {} {}: {versions}", pin.instance, pin.option));
            lines.extend(match pin.result {
                PinResult::Waiting => Some(format!(
                    "    Kix has not caught up with {} of this instance, and removes its pins together.",
                    out::list(&pin.other_pins)
                )),
                PinResult::Shared => Some(format!(
                    "    This upgrade does not move {}, which may use the same pin file.",
                    out::list(&pin.other_clusters)
                )),
                _ => pin.pin.hold_back.as_ref().map(|r| format!("    Reason: {r}")),
            });
            if let (true, Some(note)) = (removed, &pin.pin.note) {
                lines.push(format!("    Its note was: {note}"));
            }
        }
    }
    lines
}

/// Return the text of the stop for `pins`, each older than its package, with
/// the commands that decide what happens to each. `command` is the
/// `kix upgrade` command to run again.
fn stop_message(pins: &[PinReport], version: &Version, command: &str) -> String {
    let version = version.release();
    let count = match pins.len() {
        1 => "1 pin holds an app back and gives no reason".to_string(),
        n => format!("{n} pins hold an app back and give no reason"),
    };
    let mut lines = vec![
        format!("Upgrade stopped at Kix {version}, before the build: {count}."),
        String::new(),
    ];
    let mut heading = String::new();
    for pin in pins {
        let next = format!("  {}, used by {}:", pin.file, out::list(&pin.clusters));
        if next != heading {
            lines.push(next.clone());
            heading = next;
        }
        let (tag, unpinned) = (&pin.pin.tag, &pin.without_pins.tag);
        let arguments = pin.arguments();
        lines.push(format!(
            "    {} {}: {tag} ({unpinned} without pins)",
            pin.instance, pin.option
        ));
        if pin.result == PinResult::Shared {
            let others = out::list(&pin.other_clusters);
            lines.extend([
                format!(
                    "      This upgrade does not move {others}, which may use the same pin file."
                ),
                format!(
                    "      If it does, copy {} to a new file and pass that file to {} as `pins`.",
                    pin.file,
                    out::list(&pin.clusters)
                ),
                format!("      If it does not, run: kix pin rm {arguments}"),
            ]);
        } else {
            let (leave, stay) = (format!("To use {unpinned}:"), format!("To stay on {tag}:"));
            let width = leave.len().max(stay.len());
            lines.extend([
                format!("      {leave:<width$}  kix pin rm {arguments}"),
                format!("      {stay:<width$}  kix pin set {arguments} --hold-back \"<reason>\""),
            ]);
        }
    }
    lines.extend([
        String::new(),
        format!("Next: decide for each pin, then run `{command}` again."),
    ]);
    lines.join("\n")
}
