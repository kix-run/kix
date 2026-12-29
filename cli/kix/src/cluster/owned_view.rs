//! A live object as a comparison with a build sees it: the fields Kix's
//! server-side apply owns, with every value hidden that no build sets.

use std::borrow::Borrow;
use std::collections::{HashMap, HashSet};

use super::field_manager::FieldManager;
use super::revision::AppliedHashes;
use crate::manifest::keys;
use crate::manifest::types::{ResourceId, to_manifest_value};
use kube::api::DynamicObject;

/// Strip server-side fields from a DynamicObject for diffing.
///
/// Removes `uid`, `resourceVersion`, `creationTimestamp`, `generation`,
/// `selfLink`, `managedFields`, `status`, and the `last-applied-configuration`
/// annotation.
pub(crate) fn normalize_for_diff(obj: &mut DynamicObject) {
    obj.metadata.uid = None;
    obj.metadata.resource_version = None;
    obj.metadata.creation_timestamp = None;
    obj.metadata.generation = None;
    obj.metadata.managed_fields = None;
    if let Some(annotations) = obj.metadata.annotations.as_mut() {
        annotations.remove(LAST_APPLIED);
    }
    obj.metadata.annotations = obj.metadata.annotations.take().filter(|a| !a.is_empty());

    if let Some(data) = obj.data.as_object_mut() {
        if let Some(meta) = data.get_mut("metadata").and_then(|m| m.as_object_mut()) {
            meta.remove("selfLink");
            meta.remove("uid");
            meta.remove("resourceVersion");
            meta.remove("creationTimestamp");
            meta.remove("generation");
            meta.remove("managedFields");

            if let Some(annotations) = meta.get_mut("annotations").and_then(|a| a.as_object_mut()) {
                annotations.remove(LAST_APPLIED);
                if annotations.is_empty() {
                    meta.remove("annotations");
                }
            }
        }

        data.remove("status");
    }
}

/// Project `obj` onto the fieldset owned by the server-side apply of
/// `manager`'s Kix cluster ([`FieldManager::apply_entry`]), restoring
/// `apiVersion`, `kind`, `metadata.name`, and `metadata.namespace`, and
/// redacting `Secret` values.
///
/// `kix plan --read-only` and `kix snapshot` compare this view against a build. Server
/// defaults (such as deployment strategy, probe thresholds, and scheduler name)
/// are unowned or owned by a controller, so they are excluded. The notes an
/// older Kix wrote (`kix.run/activations` and `kix.run/applied-hash`) sit
/// under a separate `Update` entry and are also excluded.
///
/// Objects without a Kix `Apply` entry fall back to the full object with server
/// metadata stripped and the values [`hide_unbuilt`] covers hidden.
///
/// Every `data` key on a `Secret` is replaced with [`LIVE_VALUE_NOT_SHOWN`] (see
/// [`redact`]).
/// [`kix_owned_manifests_against`] compares both against a build.
pub(crate) fn kix_owned_view(obj: &DynamicObject, manager: &FieldManager) -> serde_json::Value {
    let mut view = unredacted_view(obj, manager);
    redact(&mut view, obj, None, manager);
    view
}

/// Build [`kix_owned_view`] before running [`redact`]. Because live values
/// remain unredacted, this value must not leave the module.
fn unredacted_view(obj: &DynamicObject, manager: &FieldManager) -> serde_json::Value {
    let Some(mut view) = super::fieldsv1::kix_owned_projection(obj, manager) else {
        let mut fallback = obj.clone();
        normalize_for_diff(&mut fallback);
        return to_manifest_value(&fallback);
    };
    if let Some(map) = view.as_object_mut() {
        for key in ["apiVersion", "kind"] {
            if let Some(v) = obj.data.get(key) {
                map.insert(key.to_string(), v.clone());
            }
        }
        let meta = map
            .entry("metadata")
            .or_insert_with(|| serde_json::json!({}));
        if let Some(meta) = meta.as_object_mut() {
            if let Some(name) = &obj.metadata.name {
                meta.insert("name".into(), serde_json::Value::String(name.clone()));
            }
            if let Some(ns) = &obj.metadata.namespace {
                meta.insert("namespace".into(), serde_json::Value::String(ns.clone()));
            }
        }
    }
    view
}

/// Placeholder for a live value that no build sets, so a diff shows the key as
/// changed without printing the live value.
pub const LIVE_VALUE_NOT_SHOWN: &str = "(live value differs from the build, not shown)";

/// [`LIVE_VALUE_NOT_SHOWN`] on the new side, when the old side differs.
pub const LIVE_VALUE_CHANGED_NOT_SHOWN: &str =
    "(live value differs from the build, changed, not shown)";

/// Hide each value in `live` that no manifest of `builds` sets at the same
/// place, and return the path of each value hidden. `before` is the object's
/// old side when `live` is its new side.
///
/// A plan is read by people who cannot read the object, so it shows only what
/// the build already says in these places:
///
/// - the `value` of a container's environment variable
/// - an item of a `command` or `args` list, which counts as set by a build
///   that has the same text anywhere in that list
/// - a value under a ConfigMap's `data` or `binaryData`
///
/// Names stay, so a diff still says which variable, argument, or key differs.
/// A `Secret` is left as it is, because plan output hides all its values.
pub(crate) fn hide_unbuilt(
    live: &mut serde_json::Value,
    builds: &[&serde_json::Value],
    before: Option<&serde_json::Value>,
) -> Vec<String> {
    let mut hidden = Vec::new();
    let config_map = live["kind"] == "ConfigMap" && live["apiVersion"] == "v1";
    hide_under("$", "", config_map, live, builds, before, &mut hidden);
    hidden
}

fn hide(
    path: String,
    value: &mut serde_json::Value,
    before: Option<&serde_json::Value>,
    hidden: &mut Vec<String>,
) {
    let marker = if before.is_some_and(|b| b != value) {
        LIVE_VALUE_CHANGED_NOT_SHOWN
    } else {
        LIVE_VALUE_NOT_SHOWN
    };
    *value = marker.into();
    hidden.push(path);
}

/// Run [`hide_unbuilt`] on `node`, which is under the key `field` or an item of
/// the list there.
fn hide_under(
    path: &str,
    field: &str,
    config_map: bool,
    node: &mut serde_json::Value,
    builds: &[&serde_json::Value],
    before: Option<&serde_json::Value>,
    hidden: &mut Vec<String>,
) {
    use serde_json::Value;

    match node {
        Value::Object(map) => {
            let variable = field == "env" && map.contains_key("name");
            let config_values = config_map && ["$.data", "$.binaryData"].contains(&path);
            for (key, child) in map.iter_mut() {
                let builds: Vec<&Value> = builds.iter().filter_map(|b| b.get(key)).collect();
                let before = before.and_then(|b| b.get(key));
                let at = format!("{path}.{key}");
                let covered = config_values || (variable && key == "value");
                if !covered {
                    hide_under(&at, key, config_map, child, &builds, before, hidden);
                } else if !builds.contains(&&*child) {
                    hide(at, child, before, hidden);
                }
            }
        }
        Value::Array(items) => {
            for (i, item) in items.iter_mut().enumerate() {
                let name = item.get("name").and_then(Value::as_str).map(str::to_string);
                let at = format!("{path}[{}]", name.clone().unwrap_or_else(|| i.to_string()));
                let same = |list: &'_ Value| -> Option<usize> {
                    match &name {
                        Some(name) => list
                            .as_array()?
                            .iter()
                            .position(|o| o.get("name").and_then(Value::as_str) == Some(name)),
                        None => Some(i),
                    }
                };
                let before = before.and_then(|b| b.get(same(b)?));
                if !(["command", "args"].contains(&field) && item.is_string()) {
                    let builds: Vec<&Value> =
                        builds.iter().filter_map(|b| b.get(same(b)?)).collect();
                    hide_under(&at, field, config_map, item, &builds, before, hidden);
                } else if !builds
                    .iter()
                    .any(|b| b.as_array().is_some_and(|list| list.contains(item)))
                {
                    hide(at, item, before, hidden);
                }
            }
        }
        _ => {}
    }
}

/// Replace each live value in `view` that `built` does not set with
/// [`LIVE_VALUE_NOT_SHOWN`].
///
/// On a `Secret`, a live value equal to the build's takes the build's
/// spelling:
///
/// Each key under `view`'s `data` moves to `stringData` when `built` sets it
/// there, and takes `built`'s value when the decoded live bytes match it.
/// Every other key, and every key when `built` is `None`, becomes
/// [`LIVE_VALUE_NOT_SHOWN`].
///
/// Kix applies a Secret's values as `data`, so it owns each key there. A key
/// that `built` takes from its SOPS file (`kix.run/secret-sources`) has no
/// value in the build, so the key is left out of the view.
///
/// Older releases of Kix applied values as `stringData`, which the API
/// server merges into `data` and never stores, so the projection of a
/// `Secret` they applied contains neither field. For each `stringData` key
/// declared in `built` and listed in Kix's fieldset, the decoded live `data`
/// value is compared and restored under `stringData` (or omitted if missing or
/// not valid UTF-8).
///
/// On any other object, [`hide_unbuilt`] runs only when there is no Kix `Apply`
/// entry, because the view otherwise holds only what Kix applied.
fn redact(
    view: &mut serde_json::Value,
    obj: &DynamicObject,
    built: Option<&serde_json::Value>,
    manager: &FieldManager,
) {
    use serde_json::{Map, Value};

    if !crate::manifest::types::is_secret(&obj.data) {
        if super::fieldsv1::kix_fieldset(obj, manager).is_none() {
            hide_unbuilt(view, built.as_slice(), None);
        }
        return;
    }
    let hidden = || Value::String(LIVE_VALUE_NOT_SHOWN.into());
    let built_data = built.and_then(|b| b.get("data")).and_then(Value::as_object);
    let built_string_data = built
        .and_then(|b| b.get("stringData"))
        .and_then(Value::as_object);
    let from_sops: Vec<&str> = built
        .and_then(|b| keys::get(b, keys::SECRET_SOURCES))
        .into_iter()
        .flat_map(|sources| sources.split(','))
        .filter_map(|pair| pair.trim().split_once('='))
        .filter(|(_, source)| *source == "sops")
        .map(|(key, _)| key)
        .collect();
    let live_data = obj.data.get("data").and_then(Value::as_object);
    let live_text = |key: &str| -> Option<String> {
        let bytes = decode_base64(live_data?.get(key)?.as_str()?)?;
        String::from_utf8(bytes).ok()
    };

    let mut string_data: Map<String, Value> = Map::new();
    let Some(map) = view.as_object_mut() else {
        return;
    };
    // The server never returns `stringData`, so redact anything present there.
    if let Some(Value::Object(found)) = map.remove("stringData") {
        string_data.extend(found.into_iter().map(|(k, _)| (k, hidden())));
    }
    if let Some(Value::Object(data)) = map.get_mut("data") {
        let keys: Vec<String> = data.keys().cloned().collect();
        for key in keys {
            if from_sops.contains(&key.as_str()) {
                data.remove(&key);
                continue;
            }
            // A key in both takes its `stringData` value, as it does on the
            // server, so the live value is compared with that one. The build's
            // own `data` value for the key never reaches the cluster.
            if let Some(built_value) = built_string_data.and_then(|d| d.get(&key)) {
                match built_data.and_then(|d| d.get(&key)) {
                    Some(ignored) => data.insert(key.clone(), ignored.clone()),
                    None => data.remove(&key),
                };
                let same = built_value.as_str().is_some()
                    && built_value.as_str() == live_text(&key).as_deref();
                string_data.insert(key, if same { built_value.clone() } else { hidden() });
                continue;
            }
            let live_bytes = live_data
                .and_then(|d| d.get(&key))
                .and_then(Value::as_str)
                .and_then(decode_base64);
            let from_data = built_data.and_then(|d| d.get(&key)).filter(|b| {
                let built_bytes = b.as_str().and_then(decode_base64);
                built_bytes.is_some() && built_bytes == live_bytes
            });
            data.insert(key, from_data.cloned().unwrap_or_else(hidden));
        }
        if data.is_empty() {
            map.remove("data");
        }
    }

    let owned = super::fieldsv1::kix_fieldset(obj, manager);
    let owned = owned
        .as_ref()
        .and_then(|f| f.get("f:stringData"))
        .and_then(Value::as_object);
    if let (Some(declared), Some(owned)) = (built_string_data, owned) {
        for (key, built_value) in declared {
            if !owned.contains_key(&format!("f:{key}")) {
                continue;
            }
            let Some(text) = live_text(key) else { continue };
            let value = if built_value.as_str() == Some(text.as_str()) {
                built_value.clone()
            } else {
                hidden()
            };
            string_data.insert(key.clone(), value);
        }
    }
    if !string_data.is_empty() {
        map.insert("stringData".into(), Value::Object(string_data));
    }
}

fn decode_base64(text: &str) -> Option<Vec<u8>> {
    use base64::Engine as _;
    base64::engine::general_purpose::STANDARD.decode(text).ok()
}

/// Project each object in `objects` with [`kix_owned_view`] and upgrade retired
/// Kix annotation domains to the current domain.
pub fn kix_owned_manifests(
    objects: impl IntoIterator<Item = impl Borrow<DynamicObject>>,
    manager: &FieldManager,
) -> impl Iterator<Item = serde_json::Value> {
    objects.into_iter().map(|obj| {
        let mut manifest = kix_owned_view(obj.borrow(), manager);
        crate::legacy_domain::upgrade_manifest(&mut manifest);
        manifest
    })
}

/// A Kix object as a comparison with a build reads it: its served form and
/// the applied hash of what it holds now.
///
/// The applied hash is computed once, from the object as the API server
/// served it ([`super::fieldsv1::applied_content_hash`]). `kix snapshot`
/// saves it beside an object whose `Secret` values it redacted
/// ([`Observed::redacted`]), because the hash of the redacted object
/// differs.
#[derive(Debug, Clone)]
pub struct Observed {
    pub obj: DynamicObject,
    /// The applied hash of `obj` as served, or `None` when it has no
    /// server-side apply entry that counts as the Kix cluster's.
    pub applied: Option<String>,
}

impl Observed {
    /// Read `obj` as served, computing its applied hash under `manager`.
    pub fn read(obj: DynamicObject, manager: &FieldManager) -> Observed {
        let applied = super::fieldsv1::applied_content_hash(&obj, manager);
        Observed { obj, applied }
    }

    /// Return this object without the `last-applied-configuration` annotation
    /// and with every `Secret` value, and every value [`hide_unbuilt`] covers
    /// that `manager` did not apply, hidden. The applied hash stays as it was
    /// read. A comparison reads the values only to show how an object the build
    /// changes differs, and a hidden value then shows as changed.
    pub fn redacted(mut self, manager: &FieldManager) -> Observed {
        if let Some(annotations) = self.obj.metadata.annotations.as_mut() {
            annotations.remove(LAST_APPLIED);
        }
        if crate::manifest::types::is_secret(&self.obj.data) {
            let hidden = serde_json::Value::String(LIVE_VALUE_NOT_SHOWN.into());
            if let Some(data) = self
                .obj
                .data
                .get_mut("data")
                .and_then(serde_json::Value::as_object_mut)
            {
                data.values_mut().for_each(|v| *v = hidden.clone());
            }
            if let Some(map) = self.obj.data.as_object_mut() {
                map.remove("stringData");
            }
        } else {
            let applied = super::fieldsv1::kix_owned_projection(&self.obj, manager);
            hide_unbuilt(&mut self.obj.data, applied.as_ref().as_slice(), None);
        }
        self
    }
}

impl std::borrow::Borrow<DynamicObject> for Observed {
    fn borrow(&self) -> &DynamicObject {
        &self.obj
    }
}

/// The annotation `kubectl apply` writes with the whole object it applied.
const LAST_APPLIED: &str = "kubectl.kubernetes.io/last-applied-configuration";

/// Build [`kix_owned_manifests`] for comparison against `built`, the
/// manifests of a build (keyed by identity hash), replacing each object the
/// build does not change with its build manifest
/// ([`kix_owned_manifests_of`]).
pub fn kix_owned_manifests_against(
    objects: impl IntoIterator<Item = DynamicObject>,
    built: &HashMap<String, &serde_json::Value>,
    applied: &AppliedHashes,
    manager: &FieldManager,
) -> Vec<serde_json::Value> {
    kix_owned_manifests_of(
        objects.into_iter().map(|o| Observed::read(o, manager)),
        built,
        applied,
        manager,
    )
}

/// Build [`kix_owned_manifests`] of `objects` for comparison against
/// `built`, the manifests of a build (keyed by identity hash), replacing
/// each object the build does not change with its build manifest.
///
/// The build does not change an object when a revision of the Kix cluster
/// holds an applied hash for the object with the object hash of its build
/// manifest ([`AppliedHashes::entry`]): Kix applied that manifest to it. The
/// build manifest is then what Kix applied. A value diff of the live object
/// cannot stand in for it, because the API server drops `omitempty` values,
/// defaults custom resources, and lets other field managers take fields.
/// That holds when the object drifted since, because drift is reported apart
/// from the diff ([`super::drift::check_object`]). It does not hold when the
/// live object matches an applied hash a revision holds for another build,
/// because another deploy wrote it then.
///
/// All other objects use their Kix-owned view after running [`redact`]
/// against the matching build manifest.
pub fn kix_owned_manifests_of(
    objects: impl IntoIterator<Item = Observed>,
    built: &HashMap<String, &serde_json::Value>,
    applied: &AppliedHashes,
    manager: &FieldManager,
) -> Vec<serde_json::Value> {
    let by_id: HashMap<ResourceId, &serde_json::Value> = built
        .values()
        .map(|m| (ResourceId::from_value(m), *m))
        .collect();
    objects
        .into_iter()
        .map(|observed| {
            let mut view = unredacted_view(&observed.obj, manager);
            crate::legacy_domain::upgrade_manifest(&mut view);
            let build = by_id.get(&ResourceId::from_value(&view)).copied();
            if let Some(manifest) = build
                && unchanged_by_build(&observed, manifest, applied)
            {
                return manifest.clone();
            }
            redact(&mut view, &observed.obj, build, manager);
            view
        })
        .collect()
}

/// The import markers of the deployed build, as a comparison of the cluster
/// with a new build takes them ([`imports_as_deployed`]).
#[derive(Debug, Default, PartialEq)]
pub struct DeployedImports {
    /// One manifest for each marker of the new build that the deployed
    /// build also has.
    pub manifests: Vec<serde_json::Value>,
    /// The markers whose content changed and whose deployed manifest no
    /// revision recorded. Their entry in `manifests` stands in for the old
    /// side, and a comparison shows them as changed with the old content
    /// not recorded.
    pub unrecorded: Vec<ResourceId>,
}

/// Return the deployed build's manifest of each import marker of `built`,
/// the manifests of a new build keyed by identity hash. `deployed` lists the
/// deployed build's markers ([`super::tenancy::Tenancy::imports_of`]).
///
/// Kix writes no object for a marker, so a comparison of the cluster with a
/// build adds the deployed markers to the live objects `live`. A marker whose
/// object hash did not change is taken as the build has it, as an object
/// the build does not change is ([`kix_owned_manifests_against`]). A changed
/// marker is taken as its revision recorded it. A revision written before
/// format 3 recorded no manifest, so the marker is listed in `unrecorded`.
/// A marker the deployed build does not have is left out.
///
/// An older Kix applied an object for each marker, and no later deploy
/// updates that object. Remove it from `live` when `deployed` lists the
/// marker, because its content may be older than the deployed build. Keep it
/// when `deployed` does not, because the oldest revisions list no markers.
pub fn imports_as_deployed(
    deployed: &[super::revision::RevisionImport],
    built: &HashMap<String, &serde_json::Value>,
    live: &mut Vec<serde_json::Value>,
) -> DeployedImports {
    let by_id: HashMap<ResourceId, &super::revision::RevisionImport> =
        deployed.iter().map(|i| (i.resource_id(), i)).collect();
    let mut out = DeployedImports::default();
    let mut markers: Vec<&serde_json::Value> = built
        .values()
        .copied()
        .filter(|m| crate::manifest::lifecycle::is_marker(m))
        .collect();
    markers.sort_by_key(|m| ResourceId::from_value(m));
    let replaced: HashSet<ResourceId> = markers
        .iter()
        .map(|m| ResourceId::from_value(m))
        .filter(|rid| by_id.contains_key(rid))
        .collect();
    live.retain(|m| !replaced.contains(&ResourceId::from_value(m)));
    for marker in markers {
        let rid = ResourceId::from_value(marker);
        let Some(import) = by_id.get(&rid) else {
            continue;
        };
        if import.hash == crate::manifest::hash::object_hash(marker) {
            out.manifests.push(marker.clone());
        } else if let Some(recorded) = &import.manifest {
            out.manifests.push(recorded.0.clone());
        } else {
            // The stand-in has no identity hash, so it never takes the new
            // build's file and the comparison reaches it.
            out.manifests
                .push(crate::manifest::hash::hashed_form(marker));
            out.unrecorded.push(rid);
        }
    }
    out
}

/// Return whether Kix last wrote the build manifest `manifest` to the
/// object: a revision holds an applied hash for the object with the
/// manifest's object hash, and the object does not match an applied hash a
/// revision holds for another build of it.
fn unchanged_by_build(
    observed: &Observed,
    manifest: &serde_json::Value,
    applied: &AppliedHashes,
) -> bool {
    let rid = super::drift::resource_id(&observed.obj);
    let Some(recorded) = applied.entry(&rid, &crate::manifest::hash::object_hash(manifest)) else {
        return false;
    };
    match &observed.applied {
        Some(live) => live == recorded || !applied.holds(&rid, live),
        None => true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cluster::revision::RevisionImport;
    use kube::api::ObjectMeta;
    use serde_json::{Value, json};
    use std::collections::BTreeMap;

    fn managed(
        manager: &str,
        operation: &str,
        subresource: Option<&str>,
        fields: serde_json::Value,
    ) -> k8s_openapi::apimachinery::pkg::apis::meta::v1::ManagedFieldsEntry {
        k8s_openapi::apimachinery::pkg::apis::meta::v1::ManagedFieldsEntry {
            manager: Some(manager.into()),
            operation: Some(operation.into()),
            subresource: subresource.map(str::to_string),
            fields_v1: Some(k8s_openapi::apimachinery::pkg::apis::meta::v1::FieldsV1(
                fields,
            )),
            ..Default::default()
        }
    }

    /// Verify that only Kix's `Apply` fieldset survives in the view, excluding
    /// Kix's `Update` bookkeeping patch, controller-owned fields, and unowned
    /// server defaults.
    fn web(command: &[&str], args: &[&str], env: Value) -> Value {
        json!({
            "apiVersion": "apps/v1", "kind": "Deployment",
            "metadata": {"name": "web", "namespace": "app"},
            "spec": {"template": {"spec": {"containers": [{
                "name": "web", "image": "web:1", "args": args, "env": env,
                "livenessProbe": {"exec": {"command": command}},
            }]}}},
        })
    }

    #[test]
    fn a_live_value_stays_only_where_a_build_sets_it() {
        let deployed = web(&[], &["--old"], json!([{"name": "OLD", "value": "o"}]));
        let new = web(
            &["check"],
            &["--port=80", "--verbose"],
            json!([{"name": "MODE", "value": "fast"}, {"name": "OTHER", "value": "made-up-1"}]),
        );
        let mut live = web(
            &["check", "made-up-2"],
            &["--verbose", "--password=made-up-3", "--old"],
            json!([
                {"name": "PASSWORD", "value": "made-up-1"},
                {"name": "MODE", "value": "fast"},
                {"name": "OLD", "value": "o"},
                {"name": "FROM", "valueFrom": {"fieldRef": {"fieldPath": "spec.nodeName"}}},
            ]),
        );
        let hidden = hide_unbuilt(&mut live, &[&deployed, &new], None);
        assert_eq!(
            live,
            web(
                &["check", LIVE_VALUE_NOT_SHOWN],
                &["--verbose", LIVE_VALUE_NOT_SHOWN, "--old"],
                json!([
                    {"name": "PASSWORD", "value": LIVE_VALUE_NOT_SHOWN},
                    {"name": "MODE", "value": "fast"},
                    {"name": "OLD", "value": "o"},
                    {"name": "FROM", "valueFrom": {"fieldRef": {"fieldPath": "spec.nodeName"}}},
                ]),
            )
        );
        let container = "$.spec.template.spec.containers[web]";
        assert_eq!(
            hidden,
            [
                format!("{container}.args[1]"),
                format!("{container}.env[PASSWORD].value"),
                format!("{container}.livenessProbe.exec.command[1]"),
            ]
        );
    }

    #[test]
    fn a_config_map_value_no_build_sets_is_hidden_and_a_change_still_shows() {
        let of = |kind: &str, data: Value| json!({"apiVersion": "v1", "kind": kind, "data": data});
        let built = of("ConfigMap", json!({"a": "1"}));
        let before = of(
            "ConfigMap",
            json!({"a": "1", "same": "made-up-1", "other": "made-up-2"}),
        );
        let mut after = of(
            "ConfigMap",
            json!({"a": "1", "same": "made-up-1", "other": "made-up-3", "added": "made-up-4"}),
        );
        hide_unbuilt(&mut after, &[&built], Some(&before));
        assert_eq!(
            after["data"],
            json!({
                "a": "1",
                "same": LIVE_VALUE_NOT_SHOWN,
                "other": LIVE_VALUE_CHANGED_NOT_SHOWN,
                "added": LIVE_VALUE_NOT_SHOWN,
            })
        );
        let mut widget = of("Widget", json!({"a": "2"}));
        assert_eq!(hide_unbuilt(&mut widget, &[], None), Vec::<String>::new());
        assert_eq!(widget["data"]["a"], "2");
    }

    #[test]
    fn a_view_and_a_snapshot_hide_what_kix_did_not_apply() {
        let live = |entries: Value| -> DynamicObject {
            let mut obj: DynamicObject = serde_json::from_value(json!({
                "apiVersion": "v1", "kind": "ConfigMap",
                "metadata": {"name": "c", "namespace": "app", "managedFields": entries,
                    "annotations": {LAST_APPLIED: "{\"data\":{\"theirs\":\"made-up-1\"}}"}},
                "data": {"ours": "1", "theirs": "made-up-1"},
            }))
            .unwrap();
            // A read of the cluster keeps the kind in the data.
            obj.data["apiVersion"] = json!("v1");
            obj.data["kind"] = json!("ConfigMap");
            obj
        };
        let manager = FieldManager::of("a");
        let made_by_another_tool = live(json!([]));
        let view = kix_owned_view(&made_by_another_tool, &manager);
        assert!(!view.to_string().contains("made-up-1"), "{view}");

        let applied = live(json!([managed(
            manager.name(),
            "Apply",
            None,
            json!({"f:data": {"f:ours": {}}})
        )]));
        let saved = Observed::read(applied, &manager).redacted(&manager).obj;
        assert_eq!(
            saved.data["data"],
            json!({"ours": "1", "theirs": LIVE_VALUE_NOT_SHOWN})
        );
        let text = serde_json::to_string(&saved).unwrap();
        assert!(!text.contains("made-up-1"), "{text}");
    }

    #[test]
    fn kix_owned_view_keeps_only_the_applied_fieldset() {
        let f_identity = format!("f:{}", keys::IDENTITY_HASH);
        let f_activations = format!("f:{}", keys::ACTIVATIONS);
        let f_applied = format!("f:{}", keys::APPLIED_HASH);
        let obj = DynamicObject {
            metadata: ObjectMeta {
                name: Some("web".into()),
                namespace: Some("app".into()),
                uid: Some("abc".into()),
                resource_version: Some("9".into()),
                labels: Some(
                    [(
                        "app.kubernetes.io/managed-by".to_string(),
                        "kix".to_string(),
                    )]
                    .into(),
                ),
                annotations: Some(
                    [
                        (keys::IDENTITY_HASH.to_string(), "h1".to_string()),
                        (keys::ACTIVATIONS.to_string(), "a1".to_string()),
                        (keys::APPLIED_HASH.to_string(), "deadbeef".to_string()),
                        (
                            "deployment.kubernetes.io/revision".to_string(),
                            "1".to_string(),
                        ),
                    ]
                    .into(),
                ),
                managed_fields: Some(vec![
                    managed(
                        "kix",
                        "Apply",
                        None,
                        json!({
                            "f:metadata": {
                                "f:annotations": {f_identity: {}},
                                "f:labels": {"f:app.kubernetes.io/managed-by": {}}
                            },
                            "f:spec": {
                                "f:replicas": {},
                                "f:selector": {},
                                "f:template": {"f:spec": {"f:containers": {
                                    "k:{\"name\":\"nginx\"}": {
                                        ".": {}, "f:name": {}, "f:image": {},
                                        "f:readinessProbe": {"f:httpGet": {"f:path": {}, "f:port": {}}}
                                    }
                                }}}
                            }
                        }),
                    ),
                    managed(
                        "kix",
                        "Update",
                        None,
                        json!({
                            "f:metadata": {"f:annotations": {f_activations: {}, f_applied: {}}}
                        }),
                    ),
                    managed(
                        "kube-controller-manager",
                        "Update",
                        Some("status"),
                        json!({
                            "f:metadata": {"f:annotations": {"f:deployment.kubernetes.io/revision": {}}},
                            "f:status": {"f:replicas": {}}
                        }),
                    ),
                ]),
                ..Default::default()
            },
            types: None,
            data: json!({
                "apiVersion": "apps/v1",
                "kind": "Deployment",
                "spec": {
                    "replicas": 2,
                    "selector": {"matchLabels": {"app": "web"}},
                    "progressDeadlineSeconds": 600,
                    "revisionHistoryLimit": 10,
                    "strategy": {"type": "RollingUpdate", "rollingUpdate": {"maxSurge": "25%"}},
                    "template": {
                        "metadata": {"creationTimestamp": null},
                        "spec": {
                            "dnsPolicy": "ClusterFirst",
                            "schedulerName": "default-scheduler",
                            "containers": [{
                                "name": "nginx",
                                "image": "nginx:1.27",
                                "terminationMessagePath": "/dev/termination-log",
                                "readinessProbe": {
                                    "httpGet": {"path": "/", "port": "http", "scheme": "HTTP"},
                                    "failureThreshold": 3,
                                    "periodSeconds": 10
                                }
                            }]
                        }
                    }
                },
                "status": {"replicas": 2}
            }),
        };

        assert_eq!(
            kix_owned_view(
                &obj,
                &crate::cluster::field_manager::FieldManager::unmigrated("a")
            ),
            json!({
                "apiVersion": "apps/v1",
                "kind": "Deployment",
                "metadata": {
                    "name": "web",
                    "namespace": "app",
                    "annotations": {keys::IDENTITY_HASH: "h1"},
                    "labels": {"app.kubernetes.io/managed-by": "kix"}
                },
                "spec": {
                    "replicas": 2,
                    "selector": {"matchLabels": {"app": "web"}},
                    "template": {"spec": {"containers": [{
                        "name": "nginx",
                        "image": "nginx:1.27",
                        "readinessProbe": {"httpGet": {"path": "/", "port": "http"}}
                    }]}}
                }
            })
        );
    }

    /// Build a live `Secret` that Kix applied with `stringData`, where the
    /// server stored only `data` plus an unowned `other` key.
    fn string_data_secret(password_b64: &str, annotations: Value) -> DynamicObject {
        let annotation_fields: serde_json::Map<String, Value> = annotations
            .as_object()
            .into_iter()
            .flatten()
            .map(|(k, _)| (format!("f:{k}"), json!({})))
            .collect();
        DynamicObject {
            metadata: ObjectMeta {
                name: Some("creds".into()),
                namespace: Some("app".into()),
                annotations: Some(
                    annotations
                        .as_object()
                        .into_iter()
                        .flatten()
                        .map(|(k, v)| (k.clone(), v.as_str().unwrap().to_string()))
                        .collect(),
                ),
                managed_fields: Some(vec![managed(
                    "kix",
                    "Apply",
                    None,
                    json!({
                        "f:metadata": {"f:annotations": annotation_fields},
                        "f:stringData": {".": {}, "f:password": {}, "f:user": {}},
                        "f:type": {}
                    }),
                )]),
                ..Default::default()
            },
            types: None,
            data: json!({
                "apiVersion": "v1",
                "kind": "Secret",
                "type": "Opaque",
                // "admin", the given password, and "x".
                "data": {"user": "YWRtaW4=", "password": password_b64, "other": "eA=="}
            }),
        }
    }

    /// An object of another API group with kind Secret is not a Kubernetes
    /// Secret, and its view keeps its values.
    #[test]
    fn kix_owned_view_of_a_custom_resource_named_secret_keeps_its_values() {
        let obj = DynamicObject {
            metadata: ObjectMeta {
                name: Some("creds".into()),
                namespace: Some("app".into()),
                ..Default::default()
            },
            types: None,
            data: json!({
                "apiVersion": "x.example/v1",
                "kind": "Secret",
                "data": {"password": "plain"}
            }),
        };
        assert_eq!(
            kix_owned_view(
                &obj,
                &crate::cluster::field_manager::FieldManager::unmigrated("a")
            )["data"]["password"],
            json!("plain")
        );
    }

    #[test]
    fn kix_owned_view_of_a_string_data_secret_holds_no_values() {
        let view = kix_owned_view(
            &string_data_secret("ZGV2LXBhc3N3b3Jk", json!({})),
            &crate::cluster::field_manager::FieldManager::unmigrated("a"),
        );
        assert!(view.get("stringData").is_none());
        assert!(view.get("data").is_none());
    }

    /// Build a live `SGCluster` where a mutating webhook added `publisher` to
    /// each extension inside an atomic list owned by Kix.
    fn webhook_defaulted_cluster(extensions: Value, applied_hash: Option<&str>) -> DynamicObject {
        applied_cluster(
            json!({"postgres": {"extensions": extensions}}),
            &[(keys::IDENTITY_HASH, "h-pg")],
            applied_hash,
        )
    }

    /// Build a live `SGCluster` whose Kix `Apply` entry owns `owned_annotations`
    /// and `spec.postgres.extensions`.
    fn applied_cluster(
        spec: Value,
        owned_annotations: &[(&str, &str)],
        applied_hash: Option<&str>,
    ) -> DynamicObject {
        let mut annotations: BTreeMap<String, String> = owned_annotations
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        let annotation_fields: serde_json::Map<String, Value> = owned_annotations
            .iter()
            .map(|(k, _)| (format!("f:{k}"), json!({})))
            .collect();
        let mut obj = DynamicObject {
            metadata: ObjectMeta {
                name: Some("postgres".into()),
                namespace: Some("data".into()),
                annotations: Some(annotations.clone()),
                managed_fields: Some(vec![managed(
                    "kix",
                    "Apply",
                    None,
                    json!({
                        "f:metadata": {"f:annotations": annotation_fields},
                        "f:spec": {"f:postgres": {"f:extensions": {}}}
                    }),
                )]),
                ..Default::default()
            },
            types: None,
            data: json!({
                "apiVersion": "stackgres.io/v1",
                "kind": "SGCluster",
                "spec": spec
            }),
        };
        let hash = match applied_hash {
            Some(h) => h.to_string(),
            None => crate::cluster::fieldsv1::applied_content_hash(
                &obj,
                &crate::cluster::field_manager::FieldManager::unmigrated("a"),
            )
            .unwrap(),
        };
        annotations.insert(keys::APPLIED_HASH.to_string(), hash);
        obj.metadata.annotations = Some(annotations);
        obj
    }

    fn diff_paths(built: &Value, compared: &Value) -> Vec<String> {
        let config = crate::manifest::diff::DiffConfig::default();
        crate::manifest::diff::engine::structural_diff(built, compared, "$", &config)
            .into_iter()
            .map(|d| d.path)
            .collect()
    }

    /// Return the applied hashes of a Kix cluster `a` whose revision names
    /// the object of `built` with its object hash and holds `applied` for
    /// it.
    fn recorded(built: &Value, applied: &str) -> AppliedHashes {
        recorded_all(&[(built, applied.to_string())])
    }

    /// Return the applied hashes of a Kix cluster `a` with one revision for
    /// each of `entries`, each naming the object of its build manifest with
    /// its object hash and holding its applied hash.
    fn recorded_all(entries: &[(&Value, String)]) -> AppliedHashes {
        use crate::cluster::revision::{Revision, RevisionMap, RevisionObject, RevisionSpec, Slot};
        let revisions: Vec<Revision> = entries
            .iter()
            .enumerate()
            .map(|(i, (built, applied))| {
                let object = RevisionObject::of_id(
                    &crate::manifest::hash::object_hash(built),
                    &ResourceId::from_value(built),
                );
                let mut revision = Revision::new(RevisionSpec::new(
                    "a",
                    Slot::Instance {
                        namespace: "data".into(),
                        name: format!("i{i}"),
                        lifecycle: None,
                    },
                    vec![object.clone()],
                ));
                revision.applied.insert(object.hash, applied.clone());
                revision
            })
            .collect();
        let record = crate::cluster::activation::Record {
            name: "r".into(),
            phase: "Active".into(),
            revisions: Some(Ok(RevisionMap {
                instances: revisions
                    .iter()
                    .enumerate()
                    .map(|(i, r)| (format!("data/i{i}"), r.name.clone()))
                    .collect(),
                cluster_level: revisions[0].name.clone(),
                kept_orphans: None,
            })),
            ..Default::default()
        };
        AppliedHashes::of([&record], &revisions)
    }

    /// Return the applied hash Kix records for `obj` as it is now.
    fn applied_now(obj: &DynamicObject) -> String {
        crate::cluster::fieldsv1::applied_content_hash(
            obj,
            &crate::cluster::field_manager::FieldManager::unmigrated("a"),
        )
        .unwrap()
    }

    /// The applied hash covers every `kix.run/*` annotation Kix sends, so a
    /// changed one is drift. A retired note, such as the package an older
    /// Kix stamped, is out of the hash and changes nothing.
    #[test]
    fn a_changed_kix_annotation_is_drift_and_a_retired_note_is_not() {
        let spec = json!({"postgres": {"extensions": [{"name": "cube"}]}});
        let manager = crate::cluster::field_manager::FieldManager::unmigrated("a");
        let applied = applied_now(&applied_cluster(
            spec.clone(),
            &[(keys::READINESS, "none")],
            None,
        ));
        let edited = applied_cluster(spec.clone(), &[(keys::READINESS, "edited")], None);
        assert!(matches!(
            crate::cluster::drift::check_object(&edited, Some(&applied), &manager).verdict,
            crate::cluster::drift::DriftVerdict::Drifted { .. }
        ));
        let moved = applied_cluster(
            spec,
            &[(keys::READINESS, "none"), (keys::PACKAGE, "postgres-old")],
            None,
        );
        assert_eq!(
            crate::cluster::drift::check_object(&moved, Some(&applied), &manager).verdict,
            crate::cluster::drift::DriftVerdict::InSync
        );
    }

    /// An object compares as its build manifest when a revision holds an
    /// applied hash for the object with the build manifest's object hash.
    /// That holds when it drifted since apply too, because drift is reported
    /// apart from the diff. An object another deploy wrote, another
    /// resource, or a build that lacks the object compares as the live view.
    #[test]
    fn an_object_the_build_does_not_change_compares_as_its_build_manifest() {
        let built = json!({
            "apiVersion": "stackgres.io/v1",
            "kind": "SGCluster",
            "metadata": {"name": "postgres", "namespace": "data",
                         "annotations": {keys::IDENTITY_HASH: "h-pg"}},
            "spec": {"postgres": {"extensions": [{"name": "cube"}]}}
        });
        let by_hash: HashMap<String, &Value> = [("h-pg".to_string(), &built)].into();
        let live_extensions = json!([{"name": "cube", "publisher": "com.ongres"}]);
        let manager = crate::cluster::field_manager::FieldManager::unmigrated("a");

        let in_sync = webhook_defaulted_cluster(live_extensions.clone(), None);
        let in_sync_hash = applied_now(&in_sync);
        let recorded = recorded(&built, &in_sync_hash);
        assert_eq!(
            kix_owned_manifests_against([in_sync], &by_hash, &recorded, &manager),
            std::slice::from_ref(&built)
        );

        let mut drifted = webhook_defaulted_cluster(live_extensions.clone(), None);
        drifted.data["spec"]["postgres"]["extensions"] = json!([{"name": "other"}]);
        let out = kix_owned_manifests_against([drifted.clone()], &by_hash, &recorded, &manager);
        assert_eq!(out[0]["spec"], built["spec"]);

        // A failed deploy wrote `drifted`, and its revision holds what it
        // applied, so the object compares as the live view.
        let failed_build = json!({"kind": "SGCluster", "apiVersion": "stackgres.io/v1",
            "metadata": {"name": "postgres", "namespace": "data"}, "spec": {}});
        let by_failed = recorded_all(&[
            (&built, in_sync_hash.clone()),
            (&failed_build, applied_now(&drifted)),
        ]);
        let out = kix_owned_manifests_against([drifted], &by_hash, &by_failed, &manager);
        assert_eq!(
            out[0]["spec"]["postgres"]["extensions"],
            json!([{"name": "other"}])
        );

        let mut renamed = webhook_defaulted_cluster(live_extensions.clone(), None);
        renamed.metadata.name = Some("other".into());
        let out = kix_owned_manifests_against([renamed], &by_hash, &recorded, &manager);
        assert_eq!(out[0]["spec"]["postgres"]["extensions"], live_extensions);

        let in_sync = webhook_defaulted_cluster(live_extensions.clone(), None);
        let out = kix_owned_manifests_against([in_sync], &HashMap::new(), &recorded, &manager);
        assert_eq!(out[0]["spec"]["postgres"]["extensions"], live_extensions);
    }

    /// Build a live object Kix applied from `built` with the identity hash
    /// `h-live`, holding `data` and the given `managedFields`. Kix's `Apply`
    /// entry also owns the identity hash annotation, as a real apply does.
    fn live_of(
        built: &Value,
        data: Value,
        mut managed_fields: Vec<k8s_openapi::apimachinery::pkg::apis::meta::v1::ManagedFieldsEntry>,
    ) -> DynamicObject {
        for entry in &mut managed_fields {
            if entry.manager.as_deref() == Some("kix")
                && let Some(fields) = &mut entry.fields_v1
            {
                fields.0["f:metadata"]["f:annotations"][format!("f:{}", keys::IDENTITY_HASH)] =
                    json!({});
            }
        }
        DynamicObject {
            metadata: ObjectMeta {
                name: built["metadata"]["name"].as_str().map(str::to_string),
                namespace: built["metadata"]["namespace"].as_str().map(str::to_string),
                annotations: Some(
                    [
                        (keys::IDENTITY_HASH.to_string(), "h-live".to_string()),
                        (keys::APPLIED_HASH.to_string(), "stamp".to_string()),
                    ]
                    .into(),
                ),
                managed_fields: Some(managed_fields),
                ..Default::default()
            },
            types: None,
            data,
        }
    }

    /// Assert that the Kix-owned view of `live` differs from `built`, so the
    /// case reproduces, and that the comparison against the build does not.
    fn assert_unchanged_by_build(built: &Value, live: DynamicObject) {
        assert!(
            !diff_paths(
                built,
                &kix_owned_view(
                    &live,
                    &crate::cluster::field_manager::FieldManager::unmigrated("a")
                )
            )
            .is_empty(),
            "the case does not reproduce"
        );
        let by_hash: HashMap<String, &Value> = [("h-live".to_string(), built)].into();
        let recorded = recorded(built, &applied_now(&live));
        let out = kix_owned_manifests_against(
            [live],
            &by_hash,
            &recorded,
            &crate::cluster::field_manager::FieldManager::unmigrated("a"),
        )
        .remove(0);
        assert_eq!(diff_paths(built, &out), Vec::<String>::new());
    }

    /// The API server drops an `omitempty` value of `""`, so the live object
    /// lacks a field the build sets. The build does not change the object.
    #[test]
    fn an_empty_string_the_server_drops_does_not_show() {
        let built = json!({
            "apiVersion": "apps/v1", "kind": "Deployment",
            "metadata": {"name": "web", "namespace": "app",
                         "annotations": {keys::IDENTITY_HASH: "h-live"}},
            "spec": {"template": {"spec": {"containers": [{
                "name": "controller", "image": "c:1",
                "env": [{"name": "EXAMPLE_PULL_SECRET", "value": ""}]
            }]}}}
        });
        let data = json!({
            "apiVersion": "apps/v1", "kind": "Deployment",
            "spec": {"template": {"spec": {"containers": [{
                "name": "controller", "image": "c:1",
                "env": [{"name": "EXAMPLE_PULL_SECRET"}]
            }]}}}
        });
        let fields = json!({"f:spec": {"f:template": {"f:spec": {"f:containers": {
            "k:{\"name\":\"controller\"}": {
                ".": {}, "f:name": {}, "f:image": {},
                "f:env": {"k:{\"name\":\"EXAMPLE_PULL_SECRET\"}": {
                    ".": {}, "f:name": {}, "f:value": {}
                }}
            }
        }}}}});
        let live = live_of(&built, data, vec![managed("kix", "Apply", None, fields)]);
        assert_unchanged_by_build(&built, live);
    }

    fn virtual_machine(spec: Value, identity: bool) -> Value {
        let mut vm = json!({
            "apiVersion": "kubevirt.io/v1", "kind": "VirtualMachine",
            "metadata": {"name": "vm", "namespace": "app"},
            "spec": spec
        });
        if identity {
            vm["metadata"]["annotations"] = json!({keys::IDENTITY_HASH: "h-live"});
        }
        vm
    }

    /// `kubectl patch` set a field to the value the build holds, so its
    /// manager owns the field and Kix's `Apply` entry does not. The build
    /// does not change the object.
    #[test]
    fn a_field_another_manager_took_at_the_same_value_does_not_show() {
        let spec = json!({"runStrategy": "Always", "template": {"spec": {"domain": {}}}});
        let built = virtual_machine(spec.clone(), true);
        let live = live_of(
            &built,
            virtual_machine(spec, false),
            vec![
                managed("kix", "Apply", None, json!({"f:spec": {"f:template": {}}})),
                managed(
                    "kubectl-patch",
                    "Update",
                    None,
                    json!({"f:spec": {"f:runStrategy": {}}}),
                ),
            ],
        );
        assert_unchanged_by_build(&built, live);
    }

    /// An operator added `creationTimestamp: null` inside each item of an
    /// atomic list Kix owns, so the live list differs from the build's. The
    /// diff engine already reads a null as unset, so this checks only that
    /// the comparison against the build shows nothing.
    #[test]
    fn a_null_creation_timestamp_in_an_atomic_list_does_not_show() {
        let template = |name: &str, live: bool| {
            let mut t = json!({"metadata": {"name": name},
                               "spec": {"storage": {"resources": {"requests": {"storage": "1Gi"}}}}});
            if live {
                t["metadata"]["creationTimestamp"] = Value::Null;
            }
            t
        };
        let spec = |live: bool| {
            json!({"runStrategy": "Always",
                   "dataVolumeTemplates": [template("vm-root", live), template("vm-scratch", live)]})
        };
        let built = virtual_machine(spec(false), true);
        let live = live_of(
            &built,
            virtual_machine(spec(true), false),
            vec![managed(
                "kix",
                "Apply",
                None,
                json!({"f:spec": {"f:runStrategy": {}, "f:dataVolumeTemplates": {}}}),
            )],
        );
        let by_hash: HashMap<String, &Value> = [("h-live".to_string(), &built)].into();
        let recorded = recorded(&built, &applied_now(&live));
        let out = kix_owned_manifests_against(
            [live],
            &by_hash,
            &recorded,
            &crate::cluster::field_manager::FieldManager::unmigrated("a"),
        )
        .remove(0);
        assert_eq!(diff_paths(&built, &out), Vec::<String>::new());
    }

    /// Compare `live` against a build holding only `built`, keyed by its
    /// identity hash or by `h-new` when it has none, with no applied hash
    /// recorded for it.
    fn compare_with_build(live: DynamicObject, built: &Value) -> Value {
        let hash = keys::get(built, keys::IDENTITY_HASH).unwrap_or("h-new");
        let by_hash: HashMap<String, &Value> = [(hash.to_string(), built)].into();
        kix_owned_manifests_against(
            [live],
            &by_hash,
            &AppliedHashes::default(),
            &crate::cluster::field_manager::FieldManager::unmigrated("a"),
        )
        .remove(0)
    }

    /// Literal `stringData` in the build: a live value equal to the build's
    /// reads as the build's, a changed one is hidden, and one that does not
    /// decode is left out. `other` is not in the build and never appears.
    #[test]
    fn a_secret_applied_with_string_data_compares_against_the_build() {
        let built = json!({
            "apiVersion": "v1", "kind": "Secret", "type": "Opaque",
            "metadata": {"name": "creds", "namespace": "app"},
            "stringData": {"user": "admin", "password": "dev-password"}
        });

        let same = compare_with_build(string_data_secret("ZGV2LXBhc3N3b3Jk", json!({})), &built);
        assert_eq!(same, built);

        // "rotated"
        let changed = compare_with_build(string_data_secret("cm90YXRlZA==", json!({})), &built);
        assert_eq!(
            changed["stringData"],
            json!({"user": "admin", "password": LIVE_VALUE_NOT_SHOWN})
        );
        assert!(!changed.to_string().contains("rotated"));

        let broken = compare_with_build(string_data_secret("not base64", json!({})), &built);
        assert_eq!(broken["stringData"], json!({"user": "admin"}));
    }

    /// A SOPS `Secret` has no `stringData` in the build, and Kix applies
    /// decrypted values through `stringData`. Verify that the live object
    /// compares equal to the build without exposing decrypted values.
    #[test]
    fn a_sops_secret_compares_unchanged_without_its_values() {
        let annotations = json!({
            keys::SOPS_SOURCE: "/nix/store/abc-secrets.yaml",
            keys::IDENTITY_HASH: "h-sec"
        });
        let built = json!({
            "apiVersion": "v1", "kind": "Secret", "type": "Opaque",
            "metadata": {"name": "creds", "namespace": "app", "annotations": annotations}
        });
        // "s3cr3t-from-sops"
        let live = || string_data_secret("czNjcjN0LWZyb20tc29wcw==", annotations.clone());

        let compared = compare_with_build(live(), &built);
        let config = crate::manifest::diff::DiffConfig::default();
        assert_eq!(
            crate::manifest::diff::engine::structural_diff(&built, &compared, "$", &config),
            vec![]
        );
        for out in [
            compared,
            kix_owned_view(
                &live(),
                &crate::cluster::field_manager::FieldManager::unmigrated("a"),
            ),
        ] {
            let text = out.to_string();
            assert!(!text.contains("s3cr3t-from-sops"), "{text}");
            assert!(!text.contains("admin"), "{text}");
        }
    }

    /// A Secret that Kix applied as `data`, with `user` inline and `password`
    /// from its SOPS file: the build holds no value for `password`, so the
    /// view leaves it out and the comparison shows no change. A key the
    /// build no longer declares still shows, hidden, as one the deploy
    /// removes.
    #[test]
    fn a_sops_secret_applied_as_data_compares_unchanged_without_its_values() {
        let annotations = |sources: &str| {
            json!({
                keys::SOPS_SOURCE: "/nix/store/abc-secrets.yaml",
                keys::SECRET_SOURCES: sources,
            })
        };
        let built = |sources: &str| {
            json!({
                "apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                "metadata": {"name": "creds", "namespace": "app",
                             "annotations": annotations(sources)},
                "stringData": {"user": "admin"}
            })
        };
        let live = || {
            let mut obj = data_secret(vec![managed(
                "kix",
                "Apply",
                None,
                json!({
                    "f:metadata": {"f:annotations": {
                        format!("f:{}", keys::SOPS_SOURCE): {},
                        format!("f:{}", keys::SECRET_SOURCES): {},
                    }},
                    "f:data": {".": {}, "f:user": {}, "f:password": {}, "f:other": {}},
                    "f:type": {}
                }),
            )]);
            let anns = obj.metadata.annotations.get_or_insert_default();
            anns.clear();
            for (k, v) in annotations("user=inline,password=sops,other=sops")
                .as_object()
                .unwrap()
            {
                anns.insert(k.clone(), v.as_str().unwrap().into());
            }
            obj
        };

        let same = built("user=inline,password=sops,other=sops");
        let compared = compare_with_build(live(), &same);
        let config = crate::manifest::diff::DiffConfig::default();
        assert_eq!(
            crate::manifest::diff::engine::structural_diff(&same, &compared, "$", &config),
            vec![]
        );
        assert_no_live_value(&compared);

        let without_other = built("user=inline,password=sops");
        let compared = compare_with_build(live(), &without_other);
        assert_eq!(compared["data"], json!({"other": LIVE_VALUE_NOT_SHOWN}));
        assert_no_live_value(&compared);
    }

    /// Build a live `Secret` with `data` keys `user`, `password`, and `other`
    /// and the given `managed_fields`.
    fn data_secret(
        managed_fields: Vec<k8s_openapi::apimachinery::pkg::apis::meta::v1::ManagedFieldsEntry>,
    ) -> DynamicObject {
        DynamicObject {
            metadata: ObjectMeta {
                name: Some("creds".into()),
                namespace: Some("app".into()),
                annotations: Some(
                    [
                        (keys::IDENTITY_HASH.to_string(), "h-sec".to_string()),
                        (keys::APPLIED_HASH.to_string(), "drifted".to_string()),
                    ]
                    .into(),
                ),
                managed_fields: Some(managed_fields),
                ..Default::default()
            },
            types: None,
            data: json!({
                "apiVersion": "v1",
                "kind": "Secret",
                "type": "Opaque",
                "data": {"user": "YWRtaW4=", "password": "cm90YXRlZA==", "other": "eA=="}
            }),
        }
    }

    fn assert_no_live_value(out: &Value) {
        let text = out.to_string();
        for live in ["cm90YXRlZA==", "rotated", "eA=="] {
            assert!(!text.contains(live), "{live} in {text}");
        }
    }

    /// Verify that a `Secret` applied through `data` that the build changes
    /// exposes no live values, keeping matching build values and replacing
    /// changed ones with [`LIVE_VALUE_NOT_SHOWN`].
    #[test]
    fn a_secret_applied_with_data_holds_no_live_value() {
        let live = || {
            data_secret(vec![managed(
                "kix",
                "Apply",
                None,
                json!({"f:data": {".": {}, "f:user": {}, "f:password": {}}, "f:type": {}}),
            )])
        };
        let view = kix_owned_view(
            &live(),
            &crate::cluster::field_manager::FieldManager::unmigrated("a"),
        );
        assert_eq!(
            view["data"],
            json!({"user": LIVE_VALUE_NOT_SHOWN, "password": LIVE_VALUE_NOT_SHOWN})
        );
        assert_no_live_value(&view);

        let built = json!({
            "apiVersion": "v1", "kind": "Secret", "type": "Opaque",
            "metadata": {"name": "creds", "namespace": "app",
                         "annotations": {keys::IDENTITY_HASH: "h-sec-new"}},
            // "admin", "dev-password"
            "data": {"user": "YWRtaW4=", "password": "ZGV2LXBhc3N3b3Jk"}
        });
        let compared = compare_with_build(live(), &built);
        assert_eq!(
            compared["data"],
            json!({"user": "YWRtaW4=", "password": LIVE_VALUE_NOT_SHOWN})
        );
        assert_no_live_value(&compared);
    }

    /// Verify that a `Secret` without a Kix `Apply` entry still redacts all
    /// live values.
    #[test]
    fn a_secret_without_an_apply_entry_holds_no_live_value() {
        let live = || {
            data_secret(vec![managed(
                "kubectl-create",
                "Update",
                None,
                json!({"f:data": {}}),
            )])
        };
        let view = kix_owned_view(
            &live(),
            &crate::cluster::field_manager::FieldManager::unmigrated("a"),
        );
        assert_eq!(
            view["data"],
            json!({"user": LIVE_VALUE_NOT_SHOWN, "password": LIVE_VALUE_NOT_SHOWN,
                   "other": LIVE_VALUE_NOT_SHOWN})
        );
        assert_no_live_value(&view);
        assert_no_live_value(
            &kix_owned_manifests([live()], &FieldManager::unmigrated("a"))
                .next()
                .unwrap(),
        );

        let built = json!({
            "apiVersion": "v1", "kind": "Secret", "type": "Opaque",
            "metadata": {"name": "creds", "namespace": "app"},
            "stringData": {"user": "admin", "password": "dev-password"}
        });
        let compared = compare_with_build(live(), &built);
        assert_eq!(
            compared["stringData"],
            json!({"user": "admin", "password": LIVE_VALUE_NOT_SHOWN})
        );
        assert_eq!(compared["data"], json!({"other": LIVE_VALUE_NOT_SHOWN}));
        assert_no_live_value(&compared);
    }

    /// A key the build sets in both `data` and `stringData` is compared with
    /// its `stringData` value, which is the one Kix sends. The build's `data`
    /// value for it stays as the build has it, so a matching live value
    /// shows no change.
    #[test]
    fn a_key_in_both_data_and_string_data_compares_with_string_data() {
        let live = || {
            data_secret(vec![managed(
                "kix",
                "Apply",
                None,
                json!({"f:data": {".": {}, "f:user": {}, "f:password": {}}, "f:type": {}}),
            )])
        };
        let built = |password: &str| {
            json!({
                "apiVersion": "v1", "kind": "Secret", "type": "Opaque",
                "metadata": {"name": "creds", "namespace": "app"},
                // "ignored"
                "data": {"user": "YWRtaW4=", "password": "aWdub3JlZA=="},
                "stringData": {"password": password}
            })
        };
        let same = built("rotated");
        let compared = compare_with_build(live(), &same);
        let config = crate::manifest::diff::DiffConfig::default();
        assert_eq!(
            crate::manifest::diff::engine::structural_diff(&same, &compared, "$", &config),
            vec![]
        );

        let compared = compare_with_build(live(), &built("new"));
        assert_eq!(
            compared["stringData"],
            json!({"password": LIVE_VALUE_NOT_SHOWN})
        );
        assert_eq!(
            compared["data"],
            json!({"user": "YWRtaW4=", "password": "aWdub3JlZA=="})
        );
        assert_no_live_value(&compared);
    }

    /// When an object has no Kix `Apply` entry, [`kix_owned_view`] falls back
    /// to the full object with server metadata stripped, and hides the values
    /// that nothing says a build set.
    #[test]
    fn kix_owned_view_falls_back_without_an_apply_entry() {
        let obj = DynamicObject {
            metadata: ObjectMeta {
                name: Some("cm".into()),
                namespace: Some("app".into()),
                uid: Some("abc".into()),
                managed_fields: Some(vec![managed(
                    "kubectl-create",
                    "Update",
                    None,
                    json!({"f:data": {}}),
                )]),
                ..Default::default()
            },
            types: None,
            data: json!({"apiVersion": "v1", "kind": "ConfigMap", "data": {"k": "v"}}),
        };
        let view = kix_owned_view(
            &obj,
            &crate::cluster::field_manager::FieldManager::unmigrated("a"),
        );
        assert_eq!(view["data"], json!({"k": LIVE_VALUE_NOT_SHOWN}));
        assert_eq!(view["metadata"]["name"], json!("cm"));
        assert!(view["metadata"].get("uid").is_none());
        assert!(view["metadata"].get("managedFields").is_none());
    }

    #[test]
    fn normalize_strips_server_fields() {
        let mut obj = DynamicObject {
            metadata: ObjectMeta {
                name: Some("test".into()),
                namespace: Some("default".into()),
                uid: Some("abc-123".into()),
                resource_version: Some("12345".into()),
                generation: Some(3),
                managed_fields: Some(vec![]),
                ..Default::default()
            },
            types: None,
            data: json!({
                "metadata": {
                    "name": "test",
                    "namespace": "default",
                    "uid": "abc-123",
                    "resourceVersion": "12345",
                    "creationTimestamp": "2026-01-01T00:00:00Z",
                    "generation": 3,
                    "selfLink": "/api/v1/namespaces/default/pods/test",
                    "managedFields": [{"manager": "kubectl"}],
                    "annotations": {
                        "kubectl.kubernetes.io/last-applied-configuration": "{}",
                        "custom-annotation": "keep"
                    }
                },
                "spec": {"replicas": 1},
                "status": {"ready": true}
            }),
        };

        normalize_for_diff(&mut obj);

        // Typed metadata fields
        assert!(obj.metadata.uid.is_none());
        assert!(obj.metadata.resource_version.is_none());
        assert!(obj.metadata.generation.is_none());
        assert!(obj.metadata.managed_fields.is_none());

        // Raw JSON fields
        let data = obj.data.as_object().unwrap();
        let meta = data["metadata"].as_object().unwrap();
        assert!(!meta.contains_key("uid"));
        assert!(!meta.contains_key("resourceVersion"));
        assert!(!meta.contains_key("creationTimestamp"));
        assert!(!meta.contains_key("generation"));
        assert!(!meta.contains_key("selfLink"));
        assert!(!meta.contains_key("managedFields"));

        // last-applied-configuration stripped, custom annotation kept
        let annotations = meta["annotations"].as_object().unwrap();
        assert!(!annotations.contains_key("kubectl.kubernetes.io/last-applied-configuration"));
        assert_eq!(annotations["custom-annotation"], "keep");

        // status removed
        assert!(!data.contains_key("status"));

        // spec preserved
        assert!(data.contains_key("spec"));
    }

    /// Build a deserialized LIST item with `kind` and `apiVersion` injected as
    /// [`super::inventory`] does.
    fn list_item() -> DynamicObject {
        let mut obj: DynamicObject = serde_json::from_value(json!({
            "metadata": { "name": "lithus-secret-operator", "namespace": "lithus-system" },
            "spec": { "replicas": 1 },
        }))
        .unwrap();
        let map = obj.data.as_object_mut().unwrap();
        map.insert("kind".into(), json!("Deployment"));
        map.insert("apiVersion".into(), json!("apps/v1"));
        obj
    }

    /// Verify that deserializing a `DynamicObject` places `metadata` on the
    /// typed field rather than inside `.data`.
    #[test]
    fn deserialized_object_keeps_metadata_out_of_data() {
        let obj = list_item();
        assert_eq!(obj.metadata.name.as_deref(), Some("lithus-secret-operator"));
        assert!(
            obj.data.get("metadata").is_none(),
            "metadata must live on the typed field, not in .data"
        );
    }

    /// Verify that [`to_manifest_value`] merges typed metadata so
    /// [`ResourceId::from_value`] extracts the resource's name and namespace.
    #[test]
    fn to_manifest_value_yields_a_matchable_resource_id() {
        let mut obj = list_item();
        normalize_for_diff(&mut obj);

        let broken = crate::manifest::types::ResourceId::from_value(&obj.data);
        assert_eq!(broken.name, "unknown", "the old .data-only path");

        let id = crate::manifest::types::ResourceId::from_value(&to_manifest_value(&obj));
        assert_eq!(id.kind, "Deployment");
        assert_eq!(id.name, "lithus-secret-operator");
        assert_eq!(id.namespace, "lithus-system");
    }

    /// Verify that [`to_manifest_value`] omits server fields cleared by
    /// [`normalize_for_diff`].
    #[test]
    fn to_manifest_value_drops_normalized_server_fields() {
        let mut obj = list_item();
        obj.metadata.uid = Some("abc-123".into());
        obj.metadata.resource_version = Some("12345".into());
        normalize_for_diff(&mut obj);

        let value = to_manifest_value(&obj);
        let meta = value.pointer("/metadata").unwrap().as_object().unwrap();
        assert!(!meta.contains_key("uid"));
        assert!(!meta.contains_key("resourceVersion"));
        assert_eq!(value.pointer("/spec/replicas").unwrap(), &json!(1));
    }

    fn marker(dns: &str) -> Value {
        json!({
            "apiVersion": crate::manifest::keys::API_VERSION,
            "kind": "PackageInstance",
            "metadata": {
                "name": "platform-dns",
                "namespace": "kube-system",
                "annotations": {
                    (crate::manifest::keys::MODE): "import",
                    (crate::manifest::keys::IMPORT_NAME): dns,
                },
            },
        })
    }

    /// The live side of a comparison takes the build's marker when the
    /// deployed build has it with the same object hash, and not when the
    /// deployed build lacks it.
    #[test]
    fn an_unchanged_import_reads_as_built() {
        let marker = marker("kube-dns");
        let deployed = vec![RevisionImport::of_marker(&marker, Vec::new())];
        let built: HashMap<String, &Value> = [("h".to_string(), &marker)].into();
        assert_eq!(
            imports_as_deployed(&deployed, &built, &mut Vec::new()),
            DeployedImports {
                manifests: vec![marker.clone()],
                unrecorded: Vec::new(),
            }
        );
        assert_eq!(
            imports_as_deployed(&[], &built, &mut Vec::new()),
            DeployedImports::default()
        );
    }

    /// The object an older Kix applied for a marker gives way to the marker
    /// the deployed build lists. It stays when the deployed build lists
    /// none, and so does every other live object.
    #[test]
    fn a_listed_import_replaces_the_object_an_older_kix_applied() {
        let leftover = marker("kube-dns");
        let new = marker("coredns");
        let other = json!({ "kind": "Service", "metadata": { "name": "web" } });
        let built: HashMap<String, &Value> = [("h".to_string(), &new)].into();

        let mut live = vec![leftover.clone(), other.clone()];
        let deployed = vec![RevisionImport::of_marker(&new, Vec::new())];
        let found = imports_as_deployed(&deployed, &built, &mut live);
        assert_eq!(found.manifests, vec![new.clone()]);
        assert_eq!(live, vec![other.clone()]);

        let mut live = vec![leftover.clone(), other.clone()];
        let found = imports_as_deployed(&[], &built, &mut live);
        assert_eq!(found, DeployedImports::default());
        assert_eq!(live, vec![leftover, other]);
    }

    /// A changed marker reads as its revision recorded it, so the
    /// comparison shows what changed.
    #[test]
    fn a_changed_import_reads_as_recorded() {
        let old = marker("kube-dns");
        let new = marker("coredns");
        let deployed = vec![RevisionImport::of_marker(&old, Vec::new())];
        let built: HashMap<String, &Value> = [("h".to_string(), &new)].into();
        assert_eq!(
            imports_as_deployed(&deployed, &built, &mut Vec::new()),
            DeployedImports {
                manifests: vec![crate::manifest::hash::hashed_form(&old)],
                unrecorded: Vec::new(),
            }
        );
    }

    /// A changed marker whose revision recorded no manifest is listed as
    /// unrecorded, with a stand-in that is never the build's own file.
    #[test]
    fn a_changed_import_without_a_recorded_manifest_is_unrecorded() {
        let old = marker("kube-dns");
        let mut new = marker("coredns");
        new["metadata"]["annotations"][crate::manifest::keys::IDENTITY_HASH] = json!("abc");
        let deployed = vec![RevisionImport {
            manifest: None,
            ..RevisionImport::of_marker(&old, Vec::new())
        }];
        let built: HashMap<String, &Value> = [("h".to_string(), &new)].into();
        let found = imports_as_deployed(&deployed, &built, &mut Vec::new());
        assert_eq!(found.unrecorded, vec![ResourceId::from_value(&new)]);
        assert_eq!(
            found.manifests,
            vec![crate::manifest::hash::hashed_form(&new)]
        );
        assert!(
            crate::manifest::keys::get(&found.manifests[0], crate::manifest::keys::IDENTITY_HASH)
                .is_none()
        );
    }
}
