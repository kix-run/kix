//! The record an install keeps so Kix can check the install later.
//!
//! Each version directory holds a `.kix-release/` directory with the
//! release's `SHA256SUMS`, its signature, and the release archive Kix
//! unpacked. [`check`] verifies the signature against the keys built into
//! Kix, the archive against `SHA256SUMS`, and every installed file against
//! the archive. Anyone who can write the data directory can change the
//! record too, but cannot make it pass, because every step leads back to a
//! signature only the release key can make. This holds only when the Kix
//! that runs the check is itself outside the data directory.

use std::collections::BTreeMap;
use std::io::Read;
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

use super::Source;
use super::verify::{self, Signed};
use crate::installs::Install;

/// The directory inside a version directory that holds the record.
pub const DIR: &str = ".kix-release";

const SUMS: &str = "SHA256SUMS";
const SIGNATURE: &str = "SHA256SUMS.sig";

/// A release's `SHA256SUMS` and its signature, as Kix fetched them.
#[derive(Debug, Clone)]
pub struct SignedSums {
    pub sums: Vec<u8>,
    pub signature: Vec<u8>,
}

impl SignedSums {
    pub fn text(&self) -> String {
        String::from_utf8_lossy(&self.sums).into_owned()
    }
}

/// Write the record of a release unpacked in `release_dir`, moving
/// `archive` into it.
pub fn write(release_dir: &Path, archive: &Path, sums: &SignedSums) -> std::io::Result<()> {
    let dir = release_dir.join(DIR);
    std::fs::create_dir(&dir)?;
    std::fs::write(dir.join(SUMS), &sums.sums)?;
    std::fs::write(dir.join(SIGNATURE), &sums.signature)?;
    let name = archive
        .file_name()
        .ok_or_else(|| std::io::Error::other("the archive path has no file name"))?;
    std::fs::rename(archive, dir.join(name))
}

/// What [`check`] found.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Check {
    /// Every installed file matches the signed release.
    Intact,
    /// The version has no record, because a Kix without this check installed
    /// it.
    NoRecord,
    /// The record does not lead back to a signed release, so Kix cannot
    /// check the files.
    BadRecord(String),
    /// These files differ from the signed release.
    Differs(Vec<Difference>),
}

/// One path that differs from the release, relative to the version
/// directory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Difference {
    pub path: PathBuf,
    pub kind: DifferenceKind,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DifferenceKind {
    Changed,
    Missing,
    Added,
}

impl DifferenceKind {
    pub fn as_str(self) -> &'static str {
        match self {
            DifferenceKind::Changed => "changed",
            DifferenceKind::Missing => "missing",
            DifferenceKind::Added => "added",
        }
    }
}

/// What one path holds: a file's SHA-256, a link's target, or another kind
/// of file. Directories are left out, since the archive may not list them.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Entry {
    File(String),
    Link(PathBuf),
    Other,
}

/// Check `install` against its record with the release keys built into Kix
/// (and the test key, where [`verify::test_key`] allows it).
pub fn check(install: &Install) -> Check {
    let keys = verify::trusted_keys(
        Signed::Sums,
        &Source::from_env(),
        verify::test_key().as_deref(),
    );
    check_with(install, &keys)
}

fn check_with(install: &Install, keys: &[(String, [u8; 32])]) -> Check {
    let dir = install.dir.join(DIR);
    if !dir.is_dir() {
        return Check::NoRecord;
    }
    let expected = match release_entries(install, &dir, keys) {
        Ok(entries) => entries,
        Err(reason) => return Check::BadRecord(reason),
    };
    let installed = match installed_entries(&install.dir) {
        Ok(entries) => entries,
        Err(e) => {
            return Check::BadRecord(format!("could not read {}: {e}", install.dir.display()));
        }
    };
    let differences = compare(&expected, &installed);
    if differences.is_empty() {
        Check::Intact
    } else {
        Check::Differs(differences)
    }
}

/// Verify the record in `dir` and return what the release archive holds,
/// keyed by path under the archive's top directory.
fn release_entries(
    install: &Install,
    dir: &Path,
    keys: &[(String, [u8; 32])],
) -> Result<BTreeMap<PathBuf, Entry>, String> {
    let read = |name: &str| {
        std::fs::read(dir.join(name)).map_err(|e| format!("could not read {DIR}/{name}: {e}"))
    };
    let sums = read(SUMS)?;
    let signature =
        verify::parse_signature(&String::from_utf8_lossy(&read(SIGNATURE)?), Signed::Sums)
            .map_err(|e| e.to_string())?;
    verify::verify(&sums, &signature, keys)
        .map_err(|e| format!("the signature of {DIR}/{SUMS} does not verify: {e}"))?;

    let archive = archive_in(dir)?;
    let name = archive
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or_default();
    let system = name
        .strip_prefix("kix-")
        .and_then(|n| n.strip_suffix(".tar.gz"))
        .ok_or_else(|| format!("{DIR}/{name} is not a release archive"))?;
    let expected = verify::sum_for(&String::from_utf8_lossy(&sums), name)
        .ok_or_else(|| format!("{DIR}/{SUMS} lists no {name}"))?;
    let got = sha256_of(
        &mut std::fs::File::open(&archive)
            .map_err(|e| format!("could not read {DIR}/{name}: {e}"))?,
    )
    .map_err(|e| format!("could not read {DIR}/{name}: {e}"))?;
    if got != expected {
        return Err(format!(
            "{DIR}/{name} does not match {SUMS} (expected {expected}, got {got})"
        ));
    }
    // `SHA256SUMS` does not name the version, but the archive's top
    // directory does. Checking it stops another release's record from
    // passing for this one.
    let top = format!("kix-{}-{system}", install.version.release());
    archive_entries(&archive, &top).map_err(|e| format!("{DIR}/{name}: {e}"))
}

/// Return the one release archive in the record directory `dir`.
fn archive_in(dir: &Path) -> Result<PathBuf, String> {
    let entries = std::fs::read_dir(dir).map_err(|e| format!("could not read {DIR}: {e}"))?;
    let archives: Vec<PathBuf> = entries
        .filter_map(Result::ok)
        .map(|e| e.path())
        .filter(|p| p.to_str().is_some_and(|p| p.ends_with(".tar.gz")))
        .collect();
    match archives.as_slice() {
        [one] => Ok(one.clone()),
        [] => Err(format!("{DIR} holds no release archive")),
        _ => Err(format!("{DIR} holds more than one release archive")),
    }
}

fn archive_entries(archive: &Path, top: &str) -> Result<BTreeMap<PathBuf, Entry>, String> {
    let file = std::fs::File::open(archive).map_err(|e| e.to_string())?;
    let mut tar = tar::Archive::new(flate2::read::GzDecoder::new(file));
    let mut entries = BTreeMap::new();
    let mut hard_links = Vec::new();
    for entry in tar.entries().map_err(|e| e.to_string())? {
        let mut entry = entry.map_err(|e| e.to_string())?;
        let path = entry.path().map_err(|e| e.to_string())?.into_owned();
        let Ok(rel) = path.strip_prefix(top) else {
            return Err(format!(
                "it is not a release of this version: {} is outside {top}/",
                path.display()
            ));
        };
        let rel = rel.to_path_buf();
        let kind = entry.header().entry_type();
        if kind.is_dir() {
            continue;
        }
        if kind.is_hard_link() {
            let target = entry
                .link_name()
                .map_err(|e| e.to_string())?
                .unwrap_or_default()
                .into_owned();
            hard_links.push((rel, target));
            continue;
        }
        let value = if kind.is_symlink() {
            Entry::Link(
                entry
                    .link_name()
                    .map_err(|e| e.to_string())?
                    .unwrap_or_default()
                    .into_owned(),
            )
        } else if kind.is_file() {
            Entry::File(sha256_of(&mut entry).map_err(|e| e.to_string())?)
        } else {
            Entry::Other
        };
        entries.insert(rel, value);
    }
    // A hard link names its target from the archive root, and unpacks as a
    // second name for the same file.
    for (rel, target) in hard_links {
        let target = target.strip_prefix(top).unwrap_or(&target).to_path_buf();
        let value = entries.get(&target).cloned().unwrap_or(Entry::Other);
        entries.insert(rel, value);
    }
    Ok(entries)
}

/// Return what the version directory `root` holds, without the record.
fn installed_entries(root: &Path) -> std::io::Result<BTreeMap<PathBuf, Entry>> {
    let mut entries = BTreeMap::new();
    let walk = walkdir::WalkDir::new(root)
        .follow_links(false)
        .min_depth(1)
        .into_iter()
        .filter_entry(|e| !(e.depth() == 1 && e.file_name() == DIR));
    for entry in walk {
        let entry = entry.map_err(std::io::Error::other)?;
        let kind = entry.file_type();
        if kind.is_dir() {
            continue;
        }
        let rel = entry
            .path()
            .strip_prefix(root)
            .map_err(std::io::Error::other)?
            .to_path_buf();
        let value = if kind.is_symlink() {
            Entry::Link(std::fs::read_link(entry.path())?)
        } else if kind.is_file() {
            Entry::File(sha256_of(&mut std::fs::File::open(entry.path())?)?)
        } else {
            Entry::Other
        };
        entries.insert(rel, value);
    }
    Ok(entries)
}

fn compare(
    expected: &BTreeMap<PathBuf, Entry>,
    installed: &BTreeMap<PathBuf, Entry>,
) -> Vec<Difference> {
    let mut paths: Vec<&PathBuf> = expected.keys().chain(installed.keys()).collect();
    paths.sort();
    paths.dedup();
    paths
        .into_iter()
        .filter_map(|path| {
            let kind = match (expected.get(path), installed.get(path)) {
                (Some(a), Some(b)) if a == b => return None,
                (Some(_), Some(_)) => DifferenceKind::Changed,
                (Some(_), None) => DifferenceKind::Missing,
                (None, _) => DifferenceKind::Added,
            };
            Some(Difference {
                path: path.clone(),
                kind,
            })
        })
        .collect()
}

impl Check {
    /// Return what this check found about `install`, for a person.
    pub fn report(&self, install: &Install) -> String {
        let v = install.version.release();
        let dir = install.dir.display();
        let next = format!(
            "If you did not make this change, find out what did before you run Kix {v}. Run `kix self install --reinstall {v}` to replace it with the signed release"
        );
        match self {
            Check::Intact => format!("Kix {v} matches its signed release"),
            Check::NoRecord => format!(
                "Kix {v} in {dir} has no copy of its signed release to check against, because the Kix or install script that installed it did not keep one. Run `kix self install --reinstall {v}` to replace it with a copy that Kix can check"
            ),
            Check::BadRecord(reason) => format!(
                "Kix {v} in {dir} cannot be checked against its signed release: {reason}. Run `kix self install --reinstall {v}` to replace it with the signed release"
            ),
            Check::Differs(differences) => {
                let mut text = format!("Kix {v} in {dir} does not match its signed release:\n");
                for d in differences {
                    text.push_str(&format!("  {:<8} {}\n", d.kind.as_str(), d.path.display()));
                }
                text.push_str(&next);
                text
            }
        }
    }
}

fn sha256_of(reader: &mut dyn Read) -> std::io::Result<String> {
    let mut hash = Sha256::new();
    std::io::copy(reader, &mut hash)?;
    Ok(verify::hex(&hash.finalize()))
}
