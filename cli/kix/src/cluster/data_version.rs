//! The version an object's data belongs to, and whether a build goes back
//! from it or moves past it.
//!
//! Some software cannot open data that a newer version of it has written. A
//! package says so with the `dataVersion` argument of the object that holds
//! the data, which the library writes as the `kix.run/data-version`
//! annotation. The package picks how much of the version counts, such as
//! `9.2` for software whose patch releases share a data format. Kix sends
//! the annotation with the object, so the live object names the version that
//! was last applied, also when the deploy that applied it failed later.

use std::cmp::Ordering;

use serde_json::Value;

use crate::manifest::keys;

/// The id of the change record for the stop on an older data version, which
/// every message that stops a deploy for it starts with.
pub const STOP_ID: &str = "K3398";

/// What can happen to the data, as sentences for a message that lists the
/// objects. The versions are the ones the package declares, which for Kafka
/// is its metadata version, so no message calls them image versions.
pub const RISK: &str = "The software may refuse the older version, fail to start on data that the newer version has used, or damage that data. Kix does not back up data and cannot undo this.";

/// The two versions of an object that a build takes back to an older one.
#[derive(
    Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize, schemars::JsonSchema,
)]
pub struct OlderDataVersion {
    /// The data version of the object before the deploy.
    pub current: String,
    /// The older data version the build gives the object.
    pub build: String,
}

impl OlderDataVersion {
    /// Return the two versions when `build` is older than `current`. Return
    /// `None` when either is missing or cannot be compared, because then Kix
    /// does not know whether the build goes back.
    pub fn of(current: Option<&str>, build: Option<&str>) -> Option<OlderDataVersion> {
        let (current, build) = (current?, build?);
        (compare(build, current)? == Ordering::Less).then(|| OlderDataVersion {
            current: current.to_string(),
            build: build.to_string(),
        })
    }
}

impl std::fmt::Display for OlderDataVersion {
    /// Write a clause that can follow the object's name.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "would go back from version {} to {}",
            self.current, self.build
        )
    }
}

/// Return whether data version `build` is newer than `current`. Return false
/// when the two cannot be compared.
pub fn is_newer(build: &str, current: &str) -> bool {
    compare(build, current) == Some(Ordering::Greater)
}

/// Return the `kix.run/data-version` annotation of `manifest`.
pub fn data_version(manifest: &Value) -> Option<&str> {
    keys::get(manifest, keys::DATA_VERSION)
}

/// Compare two versions by their numbers, so `9.10` is newer than `9.9` and
/// `9.2` equals `9.2.0`. When the numbers are equal, compare the suffixes,
/// such as `IV2` in `4.4-IV2`. Return `None` when a version does not start
/// with numbers, or when only the suffixes differ and they have no order.
fn compare(a: &str, b: &str) -> Option<Ordering> {
    let ((a, a_suffix), (b, b_suffix)) = (parse(a)?, parse(b)?);
    match a.cmp(&b) {
        Ordering::Equal if a_suffix == b_suffix => Some(Ordering::Equal),
        Ordering::Equal => {
            let ((a_word, a), (b_word, b)) = (numbered(a_suffix?)?, numbered(b_suffix?)?);
            (a_word == b_word).then(|| a.cmp(&b))
        }
        unequal => Some(unequal),
    }
}

/// Split `version` into its numbers, without trailing zeros, and the suffix
/// after the first `-`.
fn parse(version: &str) -> Option<(Vec<u64>, Option<&str>)> {
    let (numbers, suffix) = match version.split_once('-') {
        Some((numbers, suffix)) => (numbers, Some(suffix)),
        None => (version, None),
    };
    let mut numbers = numbers.split('.').map(number).collect::<Option<Vec<_>>>()?;
    while numbers.last() == Some(&0) {
        numbers.pop();
    }
    Some((numbers, suffix))
}

/// Split a suffix such as `IV2` into its word and its number.
fn numbered(suffix: &str) -> Option<(&str, u64)> {
    let digits = suffix.find(|c: char| c.is_ascii_digit())?;
    let (word, digits) = suffix.split_at(digits);
    Some((word, number(digits)?))
}

/// Parse digits alone. `u64::from_str` also takes a leading `+`.
fn number(digits: &str) -> Option<u64> {
    digits
        .bytes()
        .all(|b| b.is_ascii_digit())
        .then(|| digits.parse().ok())?
}

#[cfg(test)]
mod tests {
    use super::*;

    fn goes_back(current: &str, build: &str) -> bool {
        OlderDataVersion::of(Some(current), Some(build)).is_some()
    }

    #[test]
    fn versions_compare_by_number() {
        assert!(goes_back("9.10", "9.9"));
        assert!(!goes_back("9.9", "9.10"));
        assert!(goes_back("20.2.4", "19.2.7"));
        assert!(goes_back("20.2.4", "20.2"));
        assert!(!goes_back("9.2", "9.2.0"));
        assert!(!goes_back("9.2.0", "9.2"));
        assert!(!goes_back("9.2", "9.2"));
    }

    /// Kafka's metadata versions end in a numbered level.
    #[test]
    fn a_numbered_suffix_decides_between_equal_numbers() {
        assert!(goes_back("4.4-IV2", "4.3-IV0"));
        assert!(goes_back("4.4-IV10", "4.4-IV9"));
        assert!(!goes_back("4.4-IV2", "4.4-IV2"));
        assert!(!goes_back("4.3-IV0", "4.4-IV2"));
    }

    #[test]
    fn versions_without_an_order_are_unknown() {
        for (current, build) in [
            ("latest", "9.1"),
            ("9.2", "latest"),
            ("9.2", ""),
            ("9..2", "9.1"),
            ("9.+2", "9.1"),
            ("v9.2", "9.1"),
            ("99999999999999999999999", "9.1"),
            ("2.0.0", "2.0.0-rc1"),
            ("2.0.0-rc1", "2.0.0-beta1"),
            ("2.0.0-rc", "2.0.0-beta"),
        ] {
            assert!(!goes_back(current, build), "{current} to {build}");
        }
    }

    #[test]
    fn a_missing_version_on_either_side_is_unknown() {
        assert_eq!(OlderDataVersion::of(None, Some("9.1")), None);
        assert_eq!(OlderDataVersion::of(Some("9.2"), None), None);
        assert_eq!(OlderDataVersion::of(None, None), None);
    }
}
