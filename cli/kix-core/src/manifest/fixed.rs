//! The fixed fields of a built object: the fields Kubernetes does not let
//! change on a live object.
//!
//! The Kix library records them in the `kix.run/fixed-fields` annotation
//! ([`keys::FIXED_FIELDS`]) of each object whose kind has any. Kix does not
//! send the annotation. A deploy stores each field's hash in the object's
//! revision, and a later plan compares the stored hashes with the new
//! build's. A field whose hash differs cannot be changed in place, so the
//! deploy replaces the object: it deletes it and creates it again.

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use super::keys;

/// What a replace does to the pods and volume claims the replaced object
/// owns.
#[derive(
    Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize, schemars::JsonSchema,
)]
#[serde(rename_all = "snake_case")]
pub enum Owned {
    /// The kind owns neither pods nor claims.
    None,
    /// They stay, and the new object takes them over.
    Kept,
    /// They are deleted, and are gone before the new object is created.
    Deleted,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
struct Field {
    hash: String,
    owned: Owned,
    /// Whether the field describes the claims of new pods only, so that a
    /// replace for it changes no claim that exists.
    #[serde(default, rename = "claimsUnchanged")]
    claims_unchanged: bool,
}

/// The record a build carries for one object.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct FixedFields {
    /// The version of the rules that made the hashes.
    version: u32,
    /// Each fixed field by its dotted path, such as `spec.clusterIP`.
    fields: BTreeMap<String, Field>,
    /// Whether deleting the object deletes the data it holds.
    #[serde(default, rename = "losesData")]
    loses_data: bool,
    /// The fields the object sets that only one object may hold at a time,
    /// such as a Service's node port, by dotted path. A `*` stands for
    /// every element of a list.
    #[serde(default)]
    held: Vec<String>,
}

/// What a revision stores for one object Kix applied: the hash of each
/// fixed field by its path, and whether deleting the object deletes the
/// data it holds.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Stored {
    /// The version of the rules that made the hashes. Hashes of two
    /// versions are never compared.
    pub version: u32,
    pub fields: BTreeMap<String, String>,
    #[serde(
        default,
        rename = "losesData",
        skip_serializing_if = "std::ops::Not::not"
    )]
    pub loses_data: bool,
}

/// The fixed fields whose values differ between the object Kix last applied
/// and the new build.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FixedChange {
    /// The paths that changed, sorted.
    pub fields: Vec<String>,
    /// What the replace does to owned pods and claims. They are deleted
    /// when any changed field asks for it.
    pub owned: Owned,
    /// Whether the replace deletes data the object holds.
    pub loses_data: bool,
    /// Whether the claims that exist stay as they are although the build
    /// changes the claims it describes.
    pub claims_unchanged: bool,
}

impl FixedFields {
    /// Return the record `manifest` carries, or `None` when it has none or
    /// the annotation cannot be read.
    pub fn of(manifest: &Value) -> Option<FixedFields> {
        serde_json::from_str(keys::get(manifest, keys::FIXED_FIELDS)?).ok()
    }

    /// Return whether deleting the object deletes the data it holds.
    pub fn loses_data(&self) -> bool {
        self.loses_data
    }

    /// Return the paths of the fields `manifest` sets that only one object
    /// may hold at a time, or none when it has no readable record.
    pub fn held_by(manifest: &Value) -> Vec<String> {
        FixedFields::of(manifest)
            .map(|record| record.held)
            .unwrap_or_default()
    }

    /// Return `manifest` without the fields it sets that only one object may
    /// hold at a time ([`FixedFields::held_by`]). The check that Kubernetes
    /// accepts the new object of a replace runs while the old object still
    /// holds them, so Kubernetes would refuse the new object for them alone.
    pub fn without_held(manifest: &Value) -> Value {
        let mut out = manifest.clone();
        for path in FixedFields::held_by(manifest) {
            let keys: Vec<&str> = path.split('.').collect();
            remove_at(&mut out, &keys);
        }
        out
    }

    /// Return what a revision stores for the object.
    pub fn stored(&self) -> Stored {
        Stored {
            version: self.version,
            fields: self
                .fields
                .iter()
                .map(|(path, field)| (path.clone(), field.hash.clone()))
                .collect(),
            loses_data: self.loses_data,
        }
    }

    /// Return the fields whose hash differs from the one in `stored`, or
    /// `None` when none does.
    ///
    /// A field that only one side records is no change: the list of fixed
    /// fields can differ between two versions of the Kix library, and the
    /// build leaves out a field the cluster fills in. Records of two
    /// versions are no change either, because their hashes are made another
    /// way.
    ///
    /// The replace deletes the object Kix applied, so it loses data when
    /// either that object or the new one is recorded as taking its data
    /// with it, unless the replace keeps the claims that hold the data.
    pub fn changed_from(&self, stored: &Stored) -> Option<FixedChange> {
        if stored.version != self.version {
            return None;
        }
        let changed: Vec<(&String, &Field)> = self
            .fields
            .iter()
            .filter(|(path, field)| {
                stored
                    .fields
                    .get(*path)
                    .is_some_and(|old| *old != field.hash)
            })
            .collect();
        let owned = changed.iter().map(|(_, f)| f.owned).max()?;
        Some(FixedChange {
            claims_unchanged: owned == Owned::Kept
                && changed.iter().any(|(_, f)| f.claims_unchanged),
            fields: changed.into_iter().map(|(path, _)| path.clone()).collect(),
            owned,
            loses_data: (self.loses_data || stored.loses_data) && owned != Owned::Kept,
        })
    }
}

/// Remove the field at `keys` from `value`. A `*` key stands for every
/// element of a list.
fn remove_at(value: &mut Value, keys: &[&str]) {
    match keys {
        [] => {}
        [last] => {
            if let Some(map) = value.as_object_mut() {
                map.remove(*last);
            }
        }
        ["*", rest @ ..] => {
            if let Some(items) = value.as_array_mut() {
                for item in items {
                    remove_at(item, rest);
                }
            }
        }
        [key, rest @ ..] => {
            if let Some(inner) = value.get_mut(*key) {
                remove_at(inner, rest);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// The check of a replace sends the new object without the fields the
    /// old one holds, and leaves every other field, the record included.
    #[test]
    fn the_held_fields_are_left_out_of_the_new_object() {
        let note = json!({
            "version": 1,
            "fields": { "spec.clusterIP": { "hash": "h", "owned": "none" } },
            "held": ["spec.ports.*.nodePort", "spec.healthCheckNodePort"],
        });
        let service = json!({
            "apiVersion": "v1",
            "kind": "Service",
            "metadata": { "name": "web", "annotations": { keys::FIXED_FIELDS: note.to_string() } },
            "spec": {
                "type": "LoadBalancer",
                "clusterIP": "10.0.0.9",
                "healthCheckNodePort": 30900,
                "ports": [{ "port": 80, "nodePort": 30080 }, { "port": 443 }],
            },
        });
        assert_eq!(
            FixedFields::held_by(&service),
            ["spec.ports.*.nodePort", "spec.healthCheckNodePort"]
        );
        let checked = FixedFields::without_held(&service);
        assert_eq!(
            checked["spec"],
            json!({
                "type": "LoadBalancer",
                "clusterIP": "10.0.0.9",
                "ports": [{ "port": 80 }, { "port": 443 }],
            })
        );
        assert_eq!(checked["metadata"], service["metadata"]);

        let plain = json!({ "kind": "ConfigMap", "data": { "k": "v" } });
        assert!(FixedFields::held_by(&plain).is_empty());
        assert_eq!(FixedFields::without_held(&plain), plain);
    }

    fn manifest(note: &str) -> Value {
        json!({
            "apiVersion": "apps/v1",
            "kind": "StatefulSet",
            "metadata": { "name": "db", "annotations": { keys::FIXED_FIELDS: note } },
        })
    }

    fn versioned(version: u32, selector: &str, service: &str, loses_data: bool) -> FixedFields {
        let note = json!({
            "version": version,
            "fields": {
                "spec.selector": { "hash": selector, "owned": "deleted" },
                "spec.serviceName": { "hash": service, "owned": "kept" },
                "spec.volumeClaimTemplates":
                    { "hash": "t1", "owned": "kept", "claimsUnchanged": true },
            },
            "losesData": loses_data,
        });
        FixedFields::of(&manifest(&note.to_string())).expect("the record parses")
    }

    fn record(selector: &str, service: &str, loses_data: bool) -> FixedFields {
        versioned(1, selector, service, loses_data)
    }

    fn stored(fields: &[(&str, &str)]) -> Stored {
        Stored {
            version: 1,
            fields: fields
                .iter()
                .map(|(p, h)| (p.to_string(), h.to_string()))
                .collect(),
            loses_data: false,
        }
    }

    #[test]
    fn a_manifest_without_a_readable_record_has_none() {
        assert_eq!(FixedFields::of(&json!({ "kind": "ConfigMap" })), None);
        assert_eq!(FixedFields::of(&manifest("not json")), None);
        assert_eq!(FixedFields::of(&manifest("{\"fields\":3}")), None);
        assert_eq!(FixedFields::of(&manifest("{\"fields\":{}}")), None);
    }

    #[test]
    fn the_stored_record_holds_one_hash_for_each_field() {
        let kept = record("s1", "n1", true).stored();
        assert_eq!(
            serde_json::to_value(&kept).unwrap(),
            json!({
                "version": 1,
                "fields": {
                    "spec.selector": "s1",
                    "spec.serviceName": "n1",
                    "spec.volumeClaimTemplates": "t1",
                },
                "losesData": true,
            })
        );
        let plain = serde_json::to_value(record("s1", "n1", false).stored()).unwrap();
        assert_eq!(plain.get("losesData"), None);
    }

    #[test]
    fn equal_hashes_are_no_change() {
        let old = record("s1", "n1", true).stored();
        assert_eq!(record("s1", "n1", true).changed_from(&old), None);
    }

    #[test]
    fn a_changed_field_names_its_path_and_what_happens_to_owned_objects() {
        let old = record("s1", "n1", false).stored();
        assert_eq!(
            record("s1", "n2", false).changed_from(&old),
            Some(FixedChange {
                fields: vec!["spec.serviceName".into()],
                owned: Owned::Kept,
                loses_data: false,
                claims_unchanged: false,
            })
        );
        assert_eq!(
            record("s2", "n2", false).changed_from(&old),
            Some(FixedChange {
                fields: vec!["spec.selector".into(), "spec.serviceName".into()],
                owned: Owned::Deleted,
                loses_data: false,
                claims_unchanged: false,
            })
        );
    }

    /// Data is lost only when the replace deletes what the object owns.
    #[test]
    fn data_is_lost_only_when_owned_objects_are_deleted() {
        let old = record("s1", "n1", true).stored();
        let kept = record("s1", "n2", true).changed_from(&old).unwrap();
        assert!(!kept.loses_data);
        let deleted = record("s2", "n1", true).changed_from(&old).unwrap();
        assert!(deleted.loses_data);
    }

    /// The replace deletes the object Kix applied. A build that stops
    /// saying the data goes with the object still loses the data that the
    /// applied object takes with it.
    #[test]
    fn data_is_lost_when_only_the_applied_object_takes_it() {
        let old = record("s1", "n1", true).stored();
        let change = record("s2", "n1", false).changed_from(&old).unwrap();
        assert!(change.loses_data);
        let old = record("s1", "n1", false).stored();
        let change = record("s2", "n1", true).changed_from(&old).unwrap();
        assert!(change.loses_data);
        let change = record("s2", "n1", false).changed_from(&old).unwrap();
        assert!(!change.loses_data);
    }

    /// A changed claim template leaves the claims that exist as they are,
    /// unless the same replace deletes them.
    #[test]
    fn a_changed_claim_template_leaves_the_claims_that_exist() {
        let old = stored(&[
            ("spec.selector", "s1"),
            ("spec.serviceName", "n1"),
            ("spec.volumeClaimTemplates", "t0"),
        ]);
        let change = record("s1", "n1", false).changed_from(&old).unwrap();
        assert!(change.claims_unchanged);
        assert_eq!(change.owned, Owned::Kept);
        let change = record("s2", "n1", false).changed_from(&old).unwrap();
        assert!(!change.claims_unchanged);
    }

    /// A field only one side records is no change, whichever side it is.
    #[test]
    fn a_field_only_one_side_records_is_no_change() {
        let new = record("s1", "n1", false);
        assert_eq!(new.changed_from(&stored(&[])), None);
        assert_eq!(new.changed_from(&stored(&[("spec.selector", "s1")])), None);
        let more = stored(&[
            ("spec.selector", "s1"),
            ("spec.serviceName", "n1"),
            ("spec.gone", "x"),
        ]);
        assert_eq!(new.changed_from(&more), None);
    }

    /// Hashes made under two versions of the rules are never compared.
    #[test]
    fn records_of_two_versions_are_no_change() {
        let old = versioned(1, "s1", "n1", true).stored();
        assert_eq!(versioned(2, "s2", "n2", true).changed_from(&old), None);
    }

    /// An object that holds its data itself, such as a volume claim, owns
    /// neither pods nor claims, and a replace deletes its data.
    #[test]
    fn an_object_that_owns_nothing_loses_the_data_it_holds() {
        let note = json!({
            "version": 1,
            "fields": { "spec.storageClassName": { "hash": "c2", "owned": "none" } },
            "losesData": true,
        });
        let new = FixedFields::of(&manifest(&note.to_string())).unwrap();
        let change = new
            .changed_from(&stored(&[("spec.storageClassName", "c1")]))
            .unwrap();
        assert_eq!(change.owned, Owned::None);
        assert!(change.loses_data);
    }

    /// The kind that owns nothing sorts below the two that do, so one field
    /// that deletes pods decides for the whole replace.
    #[test]
    fn deleting_owned_objects_wins() {
        assert!(Owned::None < Owned::Kept && Owned::Kept < Owned::Deleted);
    }
}
