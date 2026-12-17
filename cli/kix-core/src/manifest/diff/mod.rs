//! Structural diff engine for K8s manifests.
//!
//! Custom differ on `serde_json::Value` with keyed-list matching
//! and path-based ignore patterns.

pub mod display;
pub mod engine;
pub mod equivalence;
pub(crate) mod ignore;
pub mod keyed_lists;

use std::collections::BTreeSet;

use serde_json::Value;

/// The type of structural difference between two values.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DiffKind {
    /// Key exists in A but not B.
    MissingInB,
    /// Key exists in B but not A.
    ExtraInB,
    /// Both have the key but values differ.
    ValueMismatch,
    /// Same key, different JSON types.
    TypeMismatch,
}

/// A single structural difference at a specific JSON path.
#[derive(Debug, Clone, PartialEq)]
pub struct Difference {
    /// JSON path where the difference occurs (e.g. `$.spec.replicas`).
    pub path: String,
    /// What kind of difference this is.
    pub kind: DiffKind,
    /// Value from side A (if applicable).
    pub a_value: Option<Value>,
    /// Value from side B (if applicable).
    pub b_value: Option<Value>,
}

impl Difference {
    pub(crate) fn missing_in_b(path: String, a_value: Value) -> Self {
        Self {
            path,
            kind: DiffKind::MissingInB,
            a_value: Some(a_value),
            b_value: None,
        }
    }

    pub(crate) fn extra_in_b(path: String, b_value: Value) -> Self {
        Self {
            path,
            kind: DiffKind::ExtraInB,
            a_value: None,
            b_value: Some(b_value),
        }
    }

    pub(crate) fn value_mismatch(path: String, a_value: Value, b_value: Value) -> Self {
        Self {
            path,
            kind: DiffKind::ValueMismatch,
            a_value: Some(a_value),
            b_value: Some(b_value),
        }
    }

    pub(crate) fn type_mismatch(path: String, a_value: Value, b_value: Value) -> Self {
        Self {
            path,
            kind: DiffKind::TypeMismatch,
            a_value: Some(a_value),
            b_value: Some(b_value),
        }
    }

    /// Return this difference as one difference per child key or list item
    /// that differs, one level down, or `None` when it has no children to
    /// split into.
    ///
    /// An added or removed object or list splits into its members, each
    /// added or removed. Two objects split by key, leaving out the members
    /// equal on both sides. A list item is named as the diff names it: by
    /// its key in a list Kubernetes merges by key, by its name in a list of
    /// named objects, and by its index otherwise.
    ///
    /// Two lists do not split. The diff reports two whole lists only when
    /// their order differs, and lists each changed item on its own, so
    /// splitting them by position would show changes that are not there.
    pub fn parts(&self) -> Option<Vec<Difference>> {
        let path = &self.path;
        match (&self.a_value, &self.b_value) {
            (None, Some(b)) => Some(
                children(path, b)?
                    .into_iter()
                    .map(|(p, v)| Difference::extra_in_b(p, v.clone()))
                    .collect(),
            ),
            (Some(a), None) => Some(
                children(path, a)?
                    .into_iter()
                    .map(|(p, v)| Difference::missing_in_b(p, v.clone()))
                    .collect(),
            ),
            (Some(Value::Object(a)), Some(Value::Object(b))) => {
                let mut keys: Vec<&String> = a.keys().chain(b.keys()).collect();
                keys.sort();
                keys.dedup();
                Some(
                    keys.into_iter()
                        .filter_map(|k| pair(format!("{path}.{k}"), a.get(k), b.get(k)))
                        .collect(),
                )
            }
            _ => None,
        }
    }
}

/// Return the members of an object or list at `path` with their diff paths,
/// or `None` for a scalar.
fn children<'a>(path: &str, value: &'a Value) -> Option<Vec<(String, &'a Value)>> {
    match value {
        Value::Object(map) => Some(
            map.iter()
                .map(|(k, v)| (format!("{path}.{k}"), v))
                .collect(),
        ),
        Value::Array(items) => {
            let leaf = keyed_lists::path_leaf(path);
            Some(match keyed_lists::try_key_lists(leaf, &[], items) {
                Some((_, keyed)) => keyed
                    .into_iter()
                    .map(|(k, v)| (format!("{path}[{k}]"), v))
                    .collect(),
                None => items
                    .iter()
                    .enumerate()
                    .map(|(i, v)| (format!("{path}[{i}]"), v))
                    .collect(),
            })
        }
        _ => None,
    }
}

/// Return the difference at `path` between `a` and `b`, or `None` when they
/// are equal.
fn pair(path: String, a: Option<&Value>, b: Option<&Value>) -> Option<Difference> {
    Some(match (a, b) {
        (Some(a), Some(b)) if a == b => return None,
        (Some(a), Some(b)) if std::mem::discriminant(a) == std::mem::discriminant(b) => {
            Difference::value_mismatch(path, a.clone(), b.clone())
        }
        (Some(a), Some(b)) => Difference::type_mismatch(path, a.clone(), b.clone()),
        (Some(a), None) => Difference::missing_in_b(path, a.clone()),
        (None, Some(b)) => Difference::extra_in_b(path, b.clone()),
        (None, None) => return None,
    })
}

/// Configuration for the diff engine.
#[derive(Debug, Clone)]
pub struct DiffConfig {
    /// JSON path patterns to ignore. Supports exact match and suffix wildcard (`*.annotations`).
    pub ignore_paths: BTreeSet<String>,
    /// Label for side A in output (e.g. "kix").
    pub a_label: String,
    /// Label for side B in output (e.g. "cluster").
    pub b_label: String,
    /// A list in a different order is a difference. Set it when both sides
    /// are what kix writes: the API server stores a list in the order it is
    /// sent, even one it merges by key, and `args` or a route list reads
    /// first to last. Leave it off against a live object, whose merged
    /// lists another manager may have reordered.
    pub ordered: bool,
}

impl Default for DiffConfig {
    fn default() -> Self {
        Self {
            ignore_paths: BTreeSet::new(),
            a_label: "a".to_string(),
            b_label: "b".to_string(),
            ordered: false,
        }
    }
}

impl DiffConfig {
    /// Construct a `DiffConfig` with the given side A and side B labels.
    pub fn new(a_label: impl Into<String>, b_label: impl Into<String>) -> Self {
        Self {
            ignore_paths: BTreeSet::new(),
            a_label: a_label.into(),
            b_label: b_label.into(),
            ordered: false,
        }
    }

    /// Return this config with list order comparison enabled; see [`DiffConfig::ordered`].
    pub fn in_order(self) -> Self {
        Self {
            ordered: true,
            ..self
        }
    }
}
