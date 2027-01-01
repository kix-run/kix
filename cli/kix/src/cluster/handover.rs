//! Take over the fields of the tool that installed an object.
//!
//! Server-side apply removes a field only when the manager that applies
//! stops setting it. When a deploy adopts an object that Helm or
//! `kubectl apply` made ([`crate::plan::decide`]), that tool's fields belong
//! to the tool's own field manager. An apply alone would leave each one the
//! build does not set on the object for good: a container under another
//! name would run beside the build's.
//!
//! Kix therefore does what Kubernetes' own client library does to move an
//! object from client-side to server-side apply. It moves the installer's
//! entry in `managedFields` to this Kix cluster's manager ([`moves`]) and
//! then applies the build. The apply removes each field the entry held that
//! the build does not set and no other manager holds. The first write
//! changes no field of the object, so a workload rolls out once.
//!
//! A dry run persists nothing, so the API server cannot be asked about the
//! second write. [`target`] computes the object the two writes leave, and
//! [`preview`] sends it as a dry-run patch. The server defaults and checks
//! it, and its answer is what the plan shows. The plan lists each field
//! that goes ([`removed`]). The run computes the same list again from the
//! object it reads and stops when a field is on it that the plan did not
//! list. Between the two writes it asks the server the same with a dry run
//! of the apply itself.
//!
//! These stay as they are:
//!
//! - fields of any other manager, such as an autoscaler or `kubectl edit`
//! - fields the build cedes (`kix.run/cede-fields`), and the status, which
//!   stay with the installer
//! - fields an installer wrote through another API version than the build
//!   uses, because the field paths of two versions can differ

use std::collections::BTreeSet;

use k8s_openapi::apimachinery::pkg::apis::meta::v1::{FieldsV1, ManagedFieldsEntry};
use kube::api::{Api, DynamicObject, Patch, PatchParams};
use serde_json::{Map, Value, json};

use super::apply::{self, Seg};
use super::drift;
use super::field_manager::FieldManager;
use super::fieldsv1;
use super::inventory;
use crate::manifest::diff::engine::structural_diff;
use crate::manifest::diff::{DiffConfig, DiffKind};
use crate::plan::document::RemovedField;
use crate::plan::server::comparable;

/// The field managers of tools that write whole objects from a manifest,
/// which the build replaces. A person's `kubectl edit` or `kubectl create`
/// and a controller's update are not among them.
const INSTALLERS: &[&str] = &[
    "helm",
    "helm-controller",
    "kustomize-controller",
    "argocd-controller",
    "kubectl-client-side-apply",
];

/// Return whether `entry` holds the fields of a tool that installed the
/// object from a manifest: one of [`INSTALLERS`], or
/// `kubectl apply --server-side`, which applies as `kubectl`. Other kubectl
/// commands can write under that name too, with `Update`.
fn is_installers(entry: &ManagedFieldsEntry) -> bool {
    entry.subresource.is_none()
        && entry.manager.as_deref().is_some_and(|m| {
            INSTALLERS.contains(&m)
                || (m == "kubectl" && entry.operation.as_deref() == Some("Apply"))
        })
}

/// How many times a takeover reads an object again because it changed
/// between the read and the write.
pub(crate) const ATTEMPTS: usize = 5;

/// The `managedFields` of an object before and after its installer's fields
/// move to Kix.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Moves {
    /// The entries to write.
    entries: Vec<ManagedFieldsEntry>,
    /// The fields Kix's entry holds after the write.
    own: Value,
    /// The fields every other entry holds after the write.
    others: Value,
    /// Whether an installer's fields still have to move. False when an
    /// earlier run moved them and stopped ([`interrupted`]).
    pub(crate) pending: bool,
}

/// Return whether an earlier run moved the installer's fields on `live` to
/// `manager` and stopped before its apply. That apply would have given the
/// object Kix's label.
pub(crate) fn interrupted(live: &DynamicObject, manager: &FieldManager) -> bool {
    !inventory::is_labelled(live)
        && live
            .metadata
            .managed_fields
            .iter()
            .flatten()
            .any(|e| is_own(e, manager))
}

/// Return whether `entry` holds the fields that `manager` applied.
fn is_own(entry: &ManagedFieldsEntry, manager: &FieldManager) -> bool {
    entry.manager.as_deref() == Some(manager.name())
        && entry.operation.as_deref() == Some("Apply")
        && entry.subresource.is_none()
}

/// Return how the installer's fields on `live` move to `manager`, for an
/// apply of `manifest`. Return `None` when no installer holds a field that
/// moves, unless an earlier run moved them and stopped ([`interrupted`]).
pub(crate) fn moves(
    live: &DynamicObject,
    manifest: &Value,
    manager: &FieldManager,
) -> Option<Moves> {
    let version = manifest.get("apiVersion").and_then(Value::as_str)?;
    let mut ceded = apply::ceded_fields(manifest);
    // A kind without a status subresource keeps its status in the main
    // entry. A plan shows no status, so the installer keeps it.
    ceded.push(vec![Seg::Field("status".into())]);
    let is_own = |e: &ManagedFieldsEntry| is_own(e, manager);
    let before = live.metadata.managed_fields.as_deref()?;
    let same_version = |e: &ManagedFieldsEntry| e.api_version.as_deref() == Some(version);
    if before.iter().any(|e| is_own(e) && !same_version(e)) {
        return None;
    }

    let mut own: Option<ManagedFieldsEntry> = None;
    let mut entries = Vec::new();
    let mut pending = false;
    for entry in before {
        let installer = is_installers(entry) && same_version(entry);
        if !installer && !is_own(entry) {
            entries.push(entry.clone());
            continue;
        }
        let Some(fields) = entry.fields_v1.as_ref().map(|f| &f.0) else {
            entries.push(entry.clone());
            continue;
        };
        let (taken, kept) = if installer {
            split(fields, &ceded, &mut Vec::new())
        } else {
            (Some(fields.clone()), None)
        };
        if let Some(kept) = kept {
            entries.push(ManagedFieldsEntry {
                fields_v1: Some(FieldsV1(kept)),
                ..entry.clone()
            });
        }
        if let Some(taken) = taken {
            pending |= installer;
            own = Some(match own {
                Some(mut own) => {
                    if let Some(held) = own.fields_v1.as_mut() {
                        unite(&mut held.0, &taken);
                    }
                    own
                }
                None => ManagedFieldsEntry {
                    manager: Some(manager.name().to_string()),
                    operation: Some("Apply".into()),
                    fields_v1: Some(FieldsV1(taken)),
                    ..entry.clone()
                },
            });
        }
    }
    let own = own.filter(|_| pending || interrupted(live, manager))?;
    let mut others = json!({});
    for fields in entries.iter().filter_map(|e| e.fields_v1.as_ref()) {
        unite(&mut others, &fields.0);
    }
    let held = own.fields_v1.as_ref()?.0.clone();
    entries.insert(0, own);
    Some(Moves {
        entries,
        own: held,
        others,
        pending,
    })
}

/// Split the fieldsV1 tree `fields` at `path` into the fields outside
/// `ceded` and the fields `ceded` covers.
fn split(
    fields: &Value,
    ceded: &[Vec<Seg>],
    path: &mut Vec<String>,
) -> (Option<Value>, Option<Value>) {
    let covered =
        drift::segs(path).is_some_and(|path| ceded.iter().any(|c| apply::covers(c, &path)));
    if covered {
        return (None, Some(fields.clone()));
    }
    let Some(children) = fields.as_object().filter(|c| !c.is_empty()) else {
        return (Some(fields.clone()), None);
    };
    let (mut outside, mut inside) = (Map::new(), Map::new());
    for (key, child) in children {
        path.push(key.clone());
        let (out, covered) = split(child, ceded, path);
        path.pop();
        if let Some(out) = out {
            outside.insert(key.clone(), out);
        }
        if let Some(covered) = covered {
            inside.insert(key.clone(), covered);
        }
    }
    let some = |m: Map<String, Value>| (!m.is_empty()).then_some(Value::Object(m));
    (some(outside), some(inside))
}

/// Add the fields of the fieldsV1 tree `more` to `fields`.
fn unite(fields: &mut Value, more: &Value) {
    let (Some(into), Some(from)) = (fields.as_object_mut(), more.as_object()) else {
        return;
    };
    for (key, child) in from {
        unite(into.entry(key.clone()).or_insert_with(|| json!({})), child);
    }
}

/// Return whether the fieldsV1 node `fields` holds the field itself, not
/// only fields below it.
fn holds_itself(fields: &Value) -> bool {
    fields
        .as_object()
        .is_none_or(|f| f.is_empty() || f.contains_key("."))
}

/// Return whether the API server tracks the field at the fieldsV1 node
/// `fields` as one value.
fn is_atomic(fields: Option<&Value>) -> bool {
    fields.and_then(Value::as_object).is_some_and(Map::is_empty)
}

/// Return the object that an apply of `sent` leaves of `live` once `moves`
/// is written: `sent` merged into `live`, without the fields Kix's entry
/// holds that `sent` does not set and no other manager holds.
pub(crate) fn target(live: &Value, sent: &Value, moves: &Moves) -> Value {
    merged(live, Some(sent), Some(&moves.own), Some(&moves.others)).unwrap_or(Value::Null)
}

/// Return [`target`] for one field, or `None` when the field goes. `sent`
/// is the build's value, and `own` and `others` the fieldsV1 nodes of the
/// field.
fn merged(
    live: &Value,
    sent: Option<&Value>,
    own: Option<&Value>,
    others: Option<&Value>,
) -> Option<Value> {
    if sent.is_none() {
        match (own, others) {
            (None, _) => return Some(live.clone()),
            (Some(own), None) if holds_itself(own) => return None,
            (Some(own), others) if is_atomic(Some(own)) || is_atomic(others) => {
                return Some(live.clone());
            }
            _ => {}
        }
    }
    let atomic = is_atomic(own) || is_atomic(others);
    match (live, sent) {
        (Value::Object(l), Some(Value::Object(s))) if !atomic => {
            Some(merged_map(l, Some(s), own, others))
        }
        (Value::Object(l), None) => Some(merged_map(l, None, own, others)),
        (Value::Array(l), Some(Value::Array(s))) if is_keyed(own) || is_keyed(others) => {
            Some(merged_list(l, s, own, others))
        }
        (Value::Array(l), None) => Some(merged_list(l, &[], own, others)),
        (_, Some(sent)) => Some(sent.clone()),
        (_, None) => Some(live.clone()),
    }
}

fn merged_map(
    live: &Map<String, Value>,
    sent: Option<&Map<String, Value>>,
    own: Option<&Value>,
    others: Option<&Value>,
) -> Value {
    let mut out = Map::new();
    for (key, value) in live {
        let field = format!("f:{key}");
        let node = |fields: Option<&'_ Value>| fields.and_then(|f| f.get(&field)).cloned();
        let (own, others) = (node(own), node(others));
        let sent = sent.and_then(|s| s.get(key));
        if let Some(value) = merged(value, sent, own.as_ref(), others.as_ref()) {
            out.insert(key.clone(), value);
        }
    }
    for (key, value) in sent.into_iter().flatten() {
        if !live.contains_key(key) {
            out.insert(key.clone(), value.clone());
        }
    }
    Value::Object(out)
}

/// Return whether the API server merges the list at the fieldsV1 node
/// `fields` item by item: it tracks items by their keys or values.
fn is_keyed(fields: Option<&Value>) -> bool {
    fields
        .and_then(Value::as_object)
        .is_some_and(|f| f.keys().any(|k| k.starts_with("k:") || k.starts_with("v:")))
}

fn merged_list(
    live: &[Value],
    sent: &[Value],
    own: Option<&Value>,
    others: Option<&Value>,
) -> Value {
    let node = |fields: Option<&Value>, i: usize| {
        fields
            .and_then(Value::as_object)
            .and_then(|f| fieldsv1::match_element(&live[i], i, f))
            .cloned()
    };
    let keys = list_keys(own).or_else(|| list_keys(others));
    let mut taken = vec![false; live.len()];
    let mut out = Vec::new();
    for item in sent {
        let same = live.iter().enumerate().position(|(i, l)| {
            !taken[i]
                && match &keys {
                    Some(keys) => keys.iter().all(|k| key_of(l, k) == key_of(item, k)),
                    None => l == item,
                }
        });
        match same {
            Some(i) => {
                taken[i] = true;
                out.extend(merged(
                    &live[i],
                    Some(item),
                    node(own, i).as_ref(),
                    node(others, i).as_ref(),
                ));
            }
            None => out.push(item.clone()),
        }
    }
    for (i, item) in live.iter().enumerate().filter(|(i, _)| !taken[*i]) {
        out.extend(merged(
            item,
            None,
            node(own, i).as_ref(),
            node(others, i).as_ref(),
        ));
    }
    Value::Array(out)
}

/// Return the names of the keys by which the API server tells the items of
/// the list at the fieldsV1 node `fields` apart, or `None` for a list it
/// does not merge by key.
fn list_keys(fields: Option<&Value>) -> Option<Vec<String>> {
    fields?.as_object()?.keys().find_map(|key| {
        let keys: Map<String, Value> = serde_json::from_str(key.strip_prefix("k:")?).ok()?;
        Some(keys.into_iter().map(|(name, _)| name).collect())
    })
}

/// Return the value of the list key `key` of `item`. A port without a
/// `protocol` is a TCP port, the one default among the list keys of
/// Kubernetes' own kinds.
fn key_of(item: &Value, key: &str) -> Value {
    match item.get(key) {
        Some(value) => value.clone(),
        None if key == "protocol" => json!("TCP"),
        None => Value::Null,
    }
}

/// What [`preview`] and [`write`] found.
#[derive(Debug)]
pub(crate) enum Answer<T> {
    Done(T),
    /// The object is no longer at the `resourceVersion` read.
    Moved,
}

/// Ask the API server, with a dry run, for the object that an apply of
/// `sent` leaves of `live` once `moves` is written.
pub(crate) async fn preview(
    api: &Api<DynamicObject>,
    live: &DynamicObject,
    sent: &Value,
    moves: &Moves,
    manager: &FieldManager,
) -> Result<Answer<DynamicObject>, kube::Error> {
    let before = fieldsv1::merge_typed_metadata(&with_all_metadata(live));
    let after = target(&before, sent, moves);
    let mut ops = Vec::new();
    replace_members(&before, &after, "", &["metadata", "status"], &mut ops);
    let (none, metadata) = (json!({}), "/metadata");
    replace_members(
        before.get("metadata").unwrap_or(&none),
        after.get("metadata").unwrap_or(&none),
        metadata,
        &["resourceVersion", "managedFields"],
        &mut ops,
    );
    send(api, live, ops, manager, true).await
}

/// Move the installer's fields on `live` to Kix, as `moves` says.
pub(crate) async fn write(
    api: &Api<DynamicObject>,
    live: &DynamicObject,
    moves: &Moves,
    manager: &FieldManager,
) -> Result<Answer<DynamicObject>, kube::Error> {
    let ops = vec![json!({
        "op": "replace",
        "path": "/metadata/managedFields",
        "value": moves.entries,
    })];
    send(api, live, ops, manager, false).await
}

/// Return `obj` with its finalizers and owner references in `data`, where
/// [`fieldsv1::merge_typed_metadata`] does not put them.
fn with_all_metadata(obj: &DynamicObject) -> DynamicObject {
    let mut out = obj.clone();
    let mut metadata = Map::new();
    if let Some(finalizers) = &obj.metadata.finalizers {
        metadata.insert("finalizers".into(), json!(finalizers));
    }
    if let Some(owners) = &obj.metadata.owner_references {
        metadata.insert("ownerReferences".into(), json!(owners));
    }
    if let Some(data) = out.data.as_object_mut() {
        data.insert("metadata".into(), Value::Object(metadata));
    }
    out
}

/// Add to `ops` the JSON patch operations that turn each member of `before`
/// at `path` into that of `after`, without the members `skip` names.
fn replace_members(before: &Value, after: &Value, path: &str, skip: &[&str], ops: &mut Vec<Value>) {
    let empty = Map::new();
    let members = |v: &'_ Value| v.as_object().cloned().unwrap_or_else(|| empty.clone());
    let (before, after) = (members(before), members(after));
    let at = |key: &str| format!("{path}/{}", key.replace('~', "~0").replace('/', "~1"));
    for (key, value) in &after {
        if !skip.contains(&key.as_str()) && before.get(key) != Some(value) {
            ops.push(json!({ "op": "add", "path": at(key), "value": value }));
        }
    }
    for key in before.keys() {
        if !skip.contains(&key.as_str()) && !after.contains_key(key) {
            ops.push(json!({ "op": "remove", "path": at(key) }));
        }
    }
}

/// Send the JSON patch `ops` for `live`, which the API server refuses once
/// the object has another `resourceVersion`.
async fn send(
    api: &Api<DynamicObject>,
    live: &DynamicObject,
    mut ops: Vec<Value>,
    manager: &FieldManager,
    dry_run: bool,
) -> Result<Answer<DynamicObject>, kube::Error> {
    let name = live.metadata.name.clone().unwrap_or_default();
    let version = live.metadata.resource_version.clone().unwrap_or_default();
    ops.insert(
        0,
        json!({ "op": "test", "path": "/metadata/resourceVersion", "value": version }),
    );
    let patch = Patch::<Value>::Json(
        serde_json::from_value(Value::Array(ops))
            .expect("a takeover is built from JSON patch operations, which always parse"),
    );
    let params = PatchParams {
        field_manager: Some(manager.name().to_string()),
        dry_run,
        ..PatchParams::default()
    };
    match api.patch(&name, &params, &patch).await {
        Ok(obj) => Ok(Answer::Done(obj)),
        // Kubernetes refuses a patch whose `test` fails with 422, and one
        // that another write overtakes with 409.
        Err(kube::Error::Api(status)) if matches!(status.code, 409 | 422) => {
            let now = api.get_opt(&name).await?;
            if now.and_then(|o| o.metadata.resource_version).as_deref() == Some(version.as_str()) {
                Err(kube::Error::Api(status))
            } else {
                Ok(Answer::Moved)
            }
        }
        Err(e) => Err(e),
    }
}

/// Return the fields of `live` that a takeover ends, sorted by path, each
/// with the managers that own it on `live`, and without its value.
/// `target` is the object without them ([`target`]), and `result` is what
/// the API server makes of it. A field the server gives its default again is
/// listed only when that changes its value ([`RemovedField::defaulted`]).
pub(crate) fn removed(live: &Value, target: &Value, result: &Value) -> Vec<RemovedField> {
    let config = DiffConfig::new("live", "planned");
    let diff = |a: &Value, b: &Value| structural_diff(&comparable(a), &comparable(b), "$", &config);
    let ended = |from: &Value| -> Vec<String> {
        diff(from, target)
            .into_iter()
            .filter(|d| d.kind == DiffKind::MissingInB)
            .map(|d| d.path)
            .collect()
    };
    // The differ writes a label key with its dots, so one path can look like
    // a part of another. A field the build sets differs in `target` under
    // its own path.
    let (all, set): (Vec<_>, Vec<_>) = diff(live, target)
        .into_iter()
        .partition(|d| d.kind == DiffKind::MissingInB);
    let is_default = |path: &str| {
        !set.iter().any(|d| d.path == path) && all.iter().any(|d| is_within(path, &d.path))
    };
    let owners: Vec<(&str, Vec<String>)> = live
        .pointer("/metadata/managedFields")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|e| {
            let held = fieldsv1::project(live, e.get("fieldsV1")?);
            Some((e.get("manager")?.as_str()?, ended(&held)))
        })
        .collect();
    let mut out: Vec<RemovedField> = diff(live, result)
        .into_iter()
        .filter_map(|d| {
            let defaulted = d.kind != DiffKind::MissingInB;
            if defaulted && !is_default(&d.path) {
                return None;
            }
            let holding = |fits: &dyn Fn(&str) -> bool| -> BTreeSet<&str> {
                owners
                    .iter()
                    .filter(|(_, held)| held.iter().any(|h| fits(h)))
                    .map(|(manager, _)| *manager)
                    .collect()
            };
            let mut managers = holding(&|h| h == d.path);
            if managers.is_empty() {
                managers = holding(&|h| is_within(h, &d.path) || is_within(&d.path, h));
            }
            Some(RemovedField {
                loses_data: !defaulted && holds_data(live, &d.path),
                managers: managers.into_iter().map(str::to_string).collect(),
                path: d.path,
                defaulted,
            })
        })
        .collect();
    out.sort();
    out
}

/// Return whether the diff path `path` of `live` is a key of a Secret or
/// ConfigMap, or all of its keys.
fn holds_data(live: &Value, path: &str) -> bool {
    live.get("apiVersion").and_then(Value::as_str) == Some("v1")
        && matches!(
            live.get("kind").and_then(Value::as_str),
            Some("Secret" | "ConfigMap")
        )
        && ["$.data", "$.binaryData"]
            .iter()
            .any(|keys| is_within(path, keys))
}

/// Return whether the diff path `path` is `outer` or lies inside it.
fn is_within(path: &str, outer: &str) -> bool {
    path.strip_prefix(outer)
        .is_some_and(|rest| rest.is_empty() || rest.starts_with(['.', '[']))
}

#[cfg(test)]
#[path = "handover_tests.rs"]
mod tests;
