//! Manifest indexing, secret redaction, and value size bounds for plan output.

use std::collections::{BTreeMap, HashMap};

use serde_json::Value;
use sha2::{Digest, Sha256};

use super::diff::resource_map_for_package;
use super::document;
use crate::eval::store_graph::StoreGraph;
use crate::manifest::diff::{DiffKind, Difference};
use crate::manifest::keys;
use crate::manifest::types::{self, ResourceId};

/// The side of a diff a manifest comes from.
#[derive(Clone, Copy)]
pub(crate) enum Side {
    Old,
    New,
}

/// The old and new manifest of every resource a diff compared, by resource
/// id, for `--detail manifests`. Built from the two graphs; `kix plan`
/// replaces each object the apiserver answered with the live object and the
/// dry-run result ([`ManifestIndex::answered`]).
pub struct ManifestIndex<'a> {
    old_graph: &'a StoreGraph,
    new_graph: &'a StoreGraph,
    old: HashMap<ResourceId, Value>,
    new: HashMap<ResourceId, Value>,
}

impl<'a> ManifestIndex<'a> {
    pub fn new(old_graph: &'a StoreGraph, new_graph: &'a StoreGraph) -> Self {
        let index = |g: &StoreGraph| {
            g.resources
                .values()
                .map(|node| {
                    (
                        ResourceId::from_value(&node.manifest),
                        node.manifest.clone(),
                    )
                })
                .collect()
        };
        Self {
            old_graph,
            new_graph,
            old: index(old_graph),
            new: index(new_graph),
        }
    }

    /// Show `live` as the old side of `rid` and `result` as the new side,
    /// each side absent when `None`.
    pub fn answered(&mut self, rid: &ResourceId, live: Option<Value>, result: Option<Value>) {
        for (side, value) in [(&mut self.old, live), (&mut self.new, result)] {
            match value {
                Some(v) => side.insert(rid.clone(), v),
                None => side.remove(rid),
            };
        }
    }

    /// Show [`OLD_NOT_RECORDED`] as the old side of each of `ids`, whose old
    /// content is not known ([`super::diff_sent`]).
    pub fn not_recorded(&mut self, ids: &[ResourceId]) {
        for id in ids {
            self.old
                .insert(id.clone(), Value::String(OLD_NOT_RECORDED.to_string()));
        }
    }

    /// Return the resources of package `key` (`namespace/name`) on `side`,
    /// including its PackageInstance.
    pub(crate) fn package_resources(&self, key: &str, side: Side) -> Vec<ResourceId> {
        let graph = match side {
            Side::Old => self.old_graph,
            Side::New => self.new_graph,
        };
        graph
            .packages
            .values()
            .find(|p| p.key() == key)
            .map(|p| resource_map_for_package(p, graph).into_keys().collect())
            .unwrap_or_default()
    }

    /// Render the old and new manifests for each resource in `ids` when
    /// present on that side.
    pub(crate) fn render<'i>(
        &self,
        ids: impl IntoIterator<Item = &'i ResourceId>,
    ) -> BTreeMap<String, document::ManifestSides> {
        ids.into_iter()
            .map(|id| {
                let old = self.old.get(id);
                let new = self.new.get(id);
                let is_secret =
                    old.is_some_and(types::is_secret) || new.is_some_and(types::is_secret);
                let sides = document::ManifestSides {
                    old: old.map(|o| shown_manifest(is_secret, o, None)),
                    new: new.map(|n| shown_manifest(is_secret, n, old)),
                };
                (id.display_id(), sides)
            })
            .collect()
    }
}

/// Placeholder for a secret value omitted from the JSON diff: a Secret's
/// `data` and `stringData` values, and the
/// `kubectl.kubernetes.io/last-applied-configuration` of any object.
pub const SECRET_NOT_SHOWN: &str = "(secret, not shown)";

/// Placeholder for a secret value on the new side when the old side has a
/// different value at the same path, so a line diff of the two manifests
/// still shows the line as changed.
pub const SECRET_CHANGED_NOT_SHOWN: &str = "(secret, changed, not shown)";

/// Placeholder for a hash that may be of a Secret's content: a Secret's
/// `kix.run/content-hash` and `kix.run/applied-hash`, and every
/// `checksum/*` annotation, where packages and Helm charts put the hash of a
/// Secret or ConfigMap a pod reads. A hash of a short secret can be reversed
/// by guessing, so it is not shown either.
pub const HASH_NOT_SHOWN: &str = "(hash, not shown)";

/// Placeholder for a hidden hash on the new side when the old side has a
/// different value at the same path.
pub const HASH_CHANGED_NOT_SHOWN: &str = "(hash, changed, not shown)";

/// The old side of an object whose old content Kix did not record, such as
/// an import marker a revision written before format 3 lists by hash only.
/// The field change at `$` holds it on the old side and the whole object on
/// the new side.
pub const OLD_NOT_RECORDED: &str = "(old content not recorded)";

/// What a hidden value is.
#[derive(Clone, Copy)]
enum Hidden {
    Secret,
    Hash,
}

/// Maximum serialized manifest size (3 MiB) shown at `--detail manifests` and
/// in a plan file. Matches the apiserver's request body limit so any object a
/// cluster can store is shown in full.
pub const MAX_SHOWN_MANIFEST_BYTES: usize = 3 * 1024 * 1024;

/// Maximum serialized field value size (16 KiB) included in a JSON diff so
/// one large CRD schema or ConfigMap entry does not bloat uploaded plans.
/// A larger object or list is shown as its members instead
/// ([`shown_changes`]).
pub const MAX_SHOWN_VALUE_BYTES: usize = 16 * 1024;

/// A value as a JSON plan shows it.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Shown {
    /// The value with secrets hidden, or a size note.
    pub value: Value,
    /// The SHA-256 of the value a size note replaced ([`value_sha256`]).
    /// `None` when the value is shown, and for every value of a Secret.
    pub sha256: Option<String>,
}

impl Shown {
    /// Return the shown value and its hash, each `None` when `shown` is.
    pub(crate) fn unzip(shown: Option<Shown>) -> (Option<Value>, Option<String>) {
        shown.map_or((None, None), |s| (Some(s.value), s.sha256))
    }
}

/// One field change as a JSON plan shows it.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ShownChange {
    pub path: String,
    pub kind: DiffKind,
    pub old: Option<Shown>,
    pub new: Option<Shown>,
}

/// Return `manifest` with secrets redacted and values capped at
/// [`MAX_SHOWN_MANIFEST_BYTES`].
fn shown_manifest(is_secret: bool, manifest: &Value, old: Option<&Value>) -> Value {
    shown_value(is_secret, "$", manifest, old, MAX_SHOWN_MANIFEST_BYTES)
}

/// Redact secret values in `value` at `path` (see [`hide_secrets`]), or
/// replace the value with a size note when it exceeds `max_bytes`.
pub(crate) fn shown_value(
    is_secret: bool,
    path: &str,
    value: &Value,
    old: Option<&Value>,
    max_bytes: usize,
) -> Value {
    shown(is_secret, path, value, old, max_bytes).value
}

/// Return `value` as [`shown_value`] does, with the SHA-256 of a value it
/// replaces with a size note.
pub(crate) fn shown(
    is_secret: bool,
    path: &str,
    value: &Value,
    old: Option<&Value>,
    max_bytes: usize,
) -> Shown {
    let mut value = value.clone();
    hide_secrets(is_secret, path, &mut value, old);
    capped(is_secret, value, max_bytes)
}

/// Return `value`, whose secrets are hidden, or its size note when it
/// exceeds `max_bytes`. The note of a Secret's value carries no hash,
/// because a hash of a short secret can be reversed by guessing.
fn capped(is_secret: bool, value: Value, max_bytes: usize) -> Shown {
    let bytes = value.to_string().len();
    if bytes <= max_bytes {
        return Shown {
            value,
            sha256: None,
        };
    }
    Shown {
        value: Value::String(format!("({bytes} bytes, not shown)")),
        sha256: (!is_secret).then(|| value_sha256(&value)),
    }
}

/// Return the lowercase hex SHA-256 of `value` in the JSON Canonicalization
/// Scheme (RFC 8785), so a reader in any language can reproduce it.
pub(crate) fn value_sha256(value: &Value) -> String {
    let mut out = String::new();
    canonical_json(value, &mut out);
    format!("{:x}", Sha256::digest(out))
}

/// Write `value` to `out` in the JSON Canonicalization Scheme (RFC 8785):
/// no whitespace, object keys sorted by their UTF-16 code units, strings
/// with only the escapes `JSON.stringify` writes, and numbers as ECMAScript
/// prints a double. The result does not depend on how `serde_json` was
/// built.
fn canonical_json(value: &Value, out: &mut String) {
    match value {
        Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Number(n) => out.push_str(&ecmascript_number(n.as_f64().unwrap_or(0.0))),
        Value::String(s) => canonical_string(s, out),
        Value::Array(items) => {
            out.push('[');
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                canonical_json(item, out);
            }
            out.push(']');
        }
        Value::Object(map) => {
            let mut entries: Vec<(&String, &Value)> = map.iter().collect();
            entries.sort_by(|(a, _), (b, _)| a.encode_utf16().cmp(b.encode_utf16()));
            out.push('{');
            for (i, (key, item)) in entries.into_iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                canonical_string(key, out);
                out.push(':');
                canonical_json(item, out);
            }
            out.push('}');
        }
    }
}

/// Write `s` as a JSON string, escaping only `"`, `\`, and control
/// characters, as `JSON.stringify` does.
fn canonical_string(s: &str, out: &mut String) {
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\u{8}' => out.push_str("\\b"),
            '\t' => out.push_str("\\t"),
            '\n' => out.push_str("\\n"),
            '\u{c}' => out.push_str("\\f"),
            '\r' => out.push_str("\\r"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

/// Return `x` as ECMAScript's `Number.prototype.toString` prints it: the
/// shortest digits that read back as `x`, in plain notation when the
/// decimal point falls within 21 places and in exponent notation otherwise.
fn ecmascript_number(x: f64) -> String {
    if x == 0.0 {
        return "0".to_string();
    }
    let sign = if x < 0.0 { "-" } else { "" };
    // Rust's `{:e}` prints the shortest round-trip digits, as `d.ddde-N`.
    let exp_form = format!("{:e}", x.abs());
    let (mantissa, exponent) = exp_form.split_once('e').unwrap_or((&exp_form, "0"));
    let digits: String = mantissa.chars().filter(char::is_ascii_digit).collect();
    let k = digits.len() as i64;
    let n = exponent.parse::<i64>().unwrap_or(0) + 1;
    let body = if k <= n && n <= 21 {
        format!("{digits}{}", "0".repeat((n - k) as usize))
    } else if 0 < n && n <= 21 {
        format!("{}.{}", &digits[..n as usize], &digits[n as usize..])
    } else if -6 < n && n <= 0 {
        format!("0.{}{digits}", "0".repeat((-n) as usize))
    } else {
        let e = n - 1;
        let e = if e < 0 {
            format!("-{}", -e)
        } else {
            format!("+{e}")
        };
        match k {
            1 => format!("{digits}e{e}"),
            _ => format!("{}.{}e{e}", &digits[..1], &digits[1..]),
        }
    };
    format!("{sign}{body}")
}

/// The bytes the split field changes of one plan may take, path and values
/// together. A plan file's header holds at most 8 MiB
/// ([`super::file::MAX_HEADER_BYTES`]), and half of it is left for the rest
/// of the plan, including the changes that need no split.
const MAX_SPLIT_BYTES: usize = 4 * 1024 * 1024;

/// The JSON values the split field changes of one plan may hold. A plan
/// file's header holds at most 1,000,000 ([`super::file::MAX_HEADER_VALUES`]),
/// and three quarters of that is left for the rest of the plan.
const MAX_SPLIT_VALUES: usize = 250_000;

/// What the split field changes of one plan may still add to it. One budget
/// serves the whole plan, and the caller spends it in a fixed order, so the
/// same plan made twice splits the same changes.
pub(crate) struct SplitBudget {
    bytes: usize,
    values: usize,
}

impl SplitBudget {
    pub(crate) fn new() -> Self {
        Self {
            bytes: MAX_SPLIT_BYTES,
            values: MAX_SPLIT_VALUES,
        }
    }

    /// Spend the cost of `changes` and return true, or return false and
    /// spend nothing when the cost passes what is left.
    fn spend(&mut self, changes: &[ShownChange]) -> bool {
        let (mut bytes, mut values) = (0, 0);
        for c in changes {
            // The entry's own keys and the change kind, beside the path and
            // the values.
            bytes += c.path.len() + 64;
            values += 3;
            for side in [&c.old, &c.new].into_iter().flatten() {
                bytes += side.value.to_string().len();
                values += value_count(&side.value);
                if let Some(hash) = &side.sha256 {
                    bytes += hash.len() + 16;
                    values += 1;
                }
            }
        }
        if bytes > self.bytes || values > self.values {
            return false;
        }
        self.bytes -= bytes;
        self.values -= values;
        true
    }
}

/// Return how many JSON values `value` holds, itself included.
fn value_count(value: &Value) -> usize {
    1 + match value {
        Value::Array(items) => items.iter().map(value_count).sum(),
        Value::Object(map) => map.values().map(value_count).sum(),
        _ => 0,
    }
}

/// Return the field changes a JSON plan shows for `d`, with secrets hidden.
///
/// A side over [`MAX_SHOWN_VALUE_BYTES`] that is an object, or that is
/// added or removed whole, is shown as its members, one change each
/// ([`Difference::parts`]), down to parts that fit or cannot be split. A
/// part still too large reads `"(N bytes, not shown)"` with its hash. When
/// the parts cost more than `budget` has left, `d` is one change with size
/// notes and hashes instead.
pub(crate) fn shown_changes(
    is_secret: bool,
    d: &Difference,
    budget: &mut SplitBudget,
) -> Vec<ShownChange> {
    shown_changes_within(is_secret, d, MAX_SHOWN_VALUE_BYTES, budget)
}

fn shown_changes_within(
    is_secret: bool,
    d: &Difference,
    max_value: usize,
    budget: &mut SplitBudget,
) -> Vec<ShownChange> {
    let d = without_secrets(is_secret, d);
    let shown = |parts: Vec<Difference>| -> Vec<ShownChange> {
        let side = |v: Option<Value>| v.map(|v| capped(is_secret, v, max_value));
        parts
            .into_iter()
            .map(|p| ShownChange {
                path: p.path,
                kind: p.kind,
                old: side(p.a_value),
                new: side(p.b_value),
            })
            .collect()
    };
    let mut parts = Vec::new();
    split(d.clone(), max_value, &mut parts);
    if parts.len() == 1 && parts[0].path == d.path {
        return shown(parts);
    }
    let changes = shown(parts);
    if budget.spend(&changes) {
        changes
    } else {
        shown(vec![d])
    }
}

/// Push `d` onto `out` when each side fits in `max_value`, or else the
/// parts it splits into, each split the same way.
fn split(d: Difference, max_value: usize, out: &mut Vec<Difference>) {
    let fits = |v: &Option<Value>| v.as_ref().is_none_or(|v| v.to_string().len() <= max_value);
    if fits(&d.a_value) && fits(&d.b_value) {
        out.push(d);
        return;
    }
    match d.parts() {
        Some(parts) => {
            for part in parts {
                split(part, max_value, out);
            }
        }
        None => out.push(d),
    }
}

/// Return `d` with secret values redacted for the text plan. Unlike the JSON
/// diff, this preserves large values so the text diff can print them line by
/// line.
pub fn without_secrets(is_secret: bool, d: &Difference) -> Difference {
    let mut d = d.clone();
    let old = d.a_value.clone();
    if let Some(value) = &mut d.a_value {
        hide_secrets(is_secret, &d.path, value, None);
    }
    if let Some(value) = &mut d.b_value {
        hide_secrets(is_secret, &d.path, value, old.as_ref());
    }
    d
}

/// Replace every secret value in `value` with [`SECRET_NOT_SHOWN`] and
/// every hash of one with [`HASH_NOT_SHOWN`], or with the `CHANGED` form
/// when `old` holds a different value at the same path. Array elements are
/// matched to `old` by position.
fn hide_secrets(is_secret: bool, path: &str, value: &mut Value, old: Option<&Value>) {
    if let Some(hidden) = hidden_at(is_secret, path) {
        let changed = old.is_some_and(|o| o != value);
        let marker = match (hidden, changed) {
            (Hidden::Secret, false) => SECRET_NOT_SHOWN,
            (Hidden::Secret, true) => SECRET_CHANGED_NOT_SHOWN,
            (Hidden::Hash, false) => HASH_NOT_SHOWN,
            (Hidden::Hash, true) => HASH_CHANGED_NOT_SHOWN,
        };
        *value = Value::String(marker.into());
        return;
    }
    match value {
        Value::Object(map) => {
            for (key, child) in map.iter_mut() {
                let old_child = old.and_then(|o| o.get(key));
                hide_secrets(is_secret, &format!("{path}.{key}"), child, old_child);
            }
        }
        Value::Array(items) => {
            for (i, child) in items.iter_mut().enumerate() {
                let old_child = old.and_then(|o| o.get(i));
                hide_secrets(is_secret, &format!("{path}[{i}]"), child, old_child);
            }
        }
        _ => {}
    }
}

/// Return what the value at `path` is when it is hidden, or `None`.
/// Because annotation keys contain dots and slashes that diff paths do not
/// escape, keys are matched by their suffix after `annotations.`.
///
/// This covers `kubectl.kubernetes.io/last-applied-configuration` on every
/// kind, because it repeats the values of the whole object. On a Secret, it
/// also covers the content and applied hashes under every domain Kix has
/// stamped.
fn hidden_at(is_secret: bool, path: &str) -> Option<Hidden> {
    if path.contains(".annotations.checksum/") {
        return Some(Hidden::Hash);
    }
    if path.strip_prefix("$.metadata.annotations.") == Some(LAST_APPLIED) {
        return Some(Hidden::Secret);
    }
    if !is_secret {
        return None;
    }
    let under = |field: &str| {
        path.starts_with(&format!("{field}.")) || path.starts_with(&format!("{field}["))
    };
    let Some(annotation) = path.strip_prefix("$.metadata.annotations.") else {
        return (under("$.data") || under("$.stringData")).then_some(Hidden::Secret);
    };
    [keys::CONTENT_HASH, keys::APPLIED_HASH]
        .iter()
        .any(|k| {
            annotation == *k
                || crate::legacy_domain::legacy_spellings(k)
                    .iter()
                    .any(|l| annotation == l)
        })
        .then_some(Hidden::Hash)
}

/// The annotation `kubectl apply` keeps the whole applied object in.
pub(super) const LAST_APPLIED: &str = "kubectl.kubernetes.io/last-applied-configuration";

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn added(path: &str, value: Value) -> Difference {
        Difference {
            path: path.into(),
            kind: DiffKind::ExtraInB,
            a_value: None,
            b_value: Some(value),
        }
    }

    fn changed(path: &str, a: Value, b: Value) -> Difference {
        Difference {
            path: path.into(),
            kind: DiffKind::ValueMismatch,
            a_value: Some(a),
            b_value: Some(b),
        }
    }

    #[test]
    fn last_applied_is_hidden_on_every_kind() {
        let d = added(
            "$.metadata.annotations",
            json!({ LAST_APPLIED: "{\"data\":{\"k\":\"made-up-1\"}}", "note": "n" }),
        );
        let shown = without_secrets(false, &d).b_value.unwrap();
        assert_eq!(
            shown,
            json!({ LAST_APPLIED: SECRET_NOT_SHOWN, "note": "n" })
        );
    }

    fn budget(bytes: usize) -> SplitBudget {
        SplitBudget {
            bytes,
            values: MAX_SPLIT_VALUES,
        }
    }

    fn paths(changes: &[ShownChange]) -> Vec<&str> {
        changes.iter().map(|c| c.path.as_str()).collect()
    }

    fn note_of(value: &Value) -> Value {
        json!(format!("({} bytes, not shown)", value.to_string().len()))
    }

    /// A large added schema reads as its fields, each shown in full, under
    /// the paths the diff gives list items.
    #[test]
    fn a_large_added_object_is_shown_as_its_members() {
        let field = |d: &str| json!({"type": "string", "description": d.repeat(120)});
        let version = |name: &str| json!({"name": name, "served": true, "storage": "z".repeat(30)});
        let schema = json!({
            "type": "object",
            "properties": {"a": field("a"), "b": field("b")},
            "versions": [version("v1beta1"), version("v1")],
        });
        let path = "$.spec.versions[v1beta1].schema.openAPIV3Schema.properties.spec.properties.eventRecorder";
        let changes = shown_changes_within(
            false,
            &added(path, schema.clone()),
            100,
            &mut budget(10_000),
        );
        assert_eq!(
            paths(&changes),
            [
                format!("{path}.properties.a.description"),
                format!("{path}.properties.a.type"),
                format!("{path}.properties.b.description"),
                format!("{path}.properties.b.type"),
                format!("{path}.type"),
                format!("{path}.versions[v1beta1]"),
                format!("{path}.versions[v1]"),
            ]
        );
        assert!(
            changes
                .iter()
                .all(|c| c.kind == DiffKind::ExtraInB && c.old.is_none())
        );
        let description = changes[0].new.as_ref().unwrap();
        let text = json!("a".repeat(120));
        assert_eq!(description.value, note_of(&text));
        assert_eq!(description.sha256, Some(value_sha256(&text)));
        assert_eq!(
            changes[5].new,
            Some(Shown {
                value: version("v1beta1"),
                sha256: None
            })
        );
    }

    /// Two large objects that differ read as the members that differ.
    #[test]
    fn a_large_changed_object_is_shown_as_the_members_that_differ() {
        let big = json!("x".repeat(200));
        let a = json!({"same": big, "small": 1, "list": [1, 2]});
        let b = json!({"same": big, "small": 2, "list": [2, 1], "extra": true});
        let changes =
            shown_changes_within(false, &changed("$.spec", a, b), 100, &mut budget(10_000));
        let shown: Vec<(&str, DiffKind, Option<Value>, Option<Value>)> = changes
            .iter()
            .map(|c| {
                (
                    c.path.as_str(),
                    c.kind.clone(),
                    c.old.as_ref().map(|s| s.value.clone()),
                    c.new.as_ref().map(|s| s.value.clone()),
                )
            })
            .collect();
        assert_eq!(
            shown,
            [
                ("$.spec.extra", DiffKind::ExtraInB, None, Some(json!(true))),
                (
                    "$.spec.list",
                    DiffKind::ValueMismatch,
                    Some(json!([1, 2])),
                    Some(json!([2, 1]))
                ),
                (
                    "$.spec.small",
                    DiffKind::ValueMismatch,
                    Some(json!(1)),
                    Some(json!(2))
                ),
            ]
        );
    }

    /// A large string cannot be split, so it reads as its size and hash.
    #[test]
    fn a_large_scalar_reads_as_its_size_and_hash() {
        let big = json!("x".repeat(MAX_SHOWN_VALUE_BYTES + 1));
        let changes = shown_changes(
            false,
            &changed("$.data.k", json!("v"), big.clone()),
            &mut SplitBudget::new(),
        );
        assert_eq!(changes.len(), 1);
        assert_eq!(
            changes[0].old,
            Some(Shown {
                value: json!("v"),
                sha256: None
            })
        );
        let new = changes[0].new.as_ref().unwrap();
        assert_eq!(new.value, note_of(&big));
        let expected = format!("{:x}", Sha256::digest(big.to_string()));
        assert_eq!(new.sha256.as_deref(), Some(expected.as_str()));
    }

    fn canonical(value: &Value) -> String {
        let mut out = String::new();
        canonical_json(value, &mut out);
        out
    }

    /// The hash is of the value in RFC 8785 form: keys sorted by UTF-16
    /// code units, whatever order the value was built in, and numbers as
    /// ECMAScript prints them.
    #[test]
    fn the_hash_is_of_the_rfc_8785_form() {
        let mut map = serde_json::Map::new();
        // U+FF61 sorts after U+1F600 by UTF-16 code units, though not by
        // code point.
        map.insert("\u{ff61}".into(), json!(1));
        map.insert("\u{1f600}".into(), json!(true));
        map.insert(
            "b".into(),
            json!([1.0, 100, 0.1, -2.5e-7, 1e21, 1e-7, 0.000001]),
        );
        map.insert("a\nb".into(), json!("tab\there \"q\" \u{1} \u{e9}"));
        map.insert("\u{e9}".into(), json!(333333333.3333333));
        let value = Value::Object(map);
        let expected = "{\"a\\nb\":\"tab\\there \\\"q\\\" \\u0001 \u{e9}\",\
                        \"b\":[1,100,0.1,-2.5e-7,1e+21,1e-7,0.000001],\
                        \"\u{e9}\":333333333.3333333,\"\u{1f600}\":true,\"\u{ff61}\":1}";
        assert_eq!(canonical(&value), expected);
        assert_eq!(
            value_sha256(&value),
            format!("{:x}", Sha256::digest(expected))
        );
    }

    /// A Secret's value too large to show has no hash, because a hash of a
    /// short secret can be reversed by guessing.
    #[test]
    fn a_large_secret_value_has_no_hash() {
        let big = json!("x".repeat(MAX_SHOWN_VALUE_BYTES + 1));
        let path = "$.metadata.annotations.note";
        let changes = shown_changes(true, &added(path, big.clone()), &mut SplitBudget::new());
        let new = changes[0].new.as_ref().unwrap();
        assert_eq!(new.value, note_of(&big));
        assert_eq!(new.sha256, None);

        let data = json!({"k": "x".repeat(MAX_SHOWN_VALUE_BYTES + 1)});
        let changes = shown_changes(true, &added("$.data", data), &mut SplitBudget::new());
        assert_eq!(paths(&changes), ["$.data"]);
        assert_eq!(
            changes[0].new,
            Some(Shown {
                value: json!({"k": SECRET_NOT_SHOWN}),
                sha256: None
            })
        );
    }

    /// When the parts would pass the total bound, the difference stays one
    /// change with size notes and hashes.
    #[test]
    fn parts_over_the_total_bound_fall_back_to_one_note() {
        let value = json!({"a": "x".repeat(80), "b": "y".repeat(80)});
        let d = added("$.spec", value.clone());
        assert_eq!(
            shown_changes_within(false, &d, 100, &mut budget(1_000)).len(),
            2
        );

        let changes = shown_changes_within(false, &d, 100, &mut budget(150));
        assert_eq!(paths(&changes), ["$.spec"]);
        let new = changes[0].new.as_ref().unwrap();
        assert_eq!(new.value, note_of(&value));
        assert_eq!(new.sha256, Some(value_sha256(&value)));
    }
}
