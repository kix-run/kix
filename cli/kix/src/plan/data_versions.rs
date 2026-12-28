//! The changes of an object's data version that a plan warns of.
//!
//! Software often changes its stored data when a new version first starts,
//! and the older version may then not be able to use that data. A package
//! names the version with `dataVersion`
//! ([`crate::cluster::data_version`]), so a plan can say before a deploy
//! which objects reach a newer one. It also names an object whose build
//! sets no version, such as a build from before the package set one,
//! because that build may run older software. A deploy that is known to go
//! back stops ([`crate::cluster::migrate::goes_back`]), and these do not.

use std::collections::{HashMap, HashSet};

use serde_json::Value;

use super::PackageDiff;
use super::document::{DataVersionChange, WriteChange};
use crate::cluster::data_version::{data_version, is_newer};
use crate::cluster::migrate::slot_or_name;
use crate::manifest::types::ResourceId;

/// What is known of an object's data version before the deploy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Before<'a> {
    /// The object does not exist, so it has no data from before.
    NoObject,
    /// The object exists and carries no data version, because the build
    /// that made it did not set one.
    NotRecorded,
    Version(&'a str),
}

impl<'a> Before<'a> {
    /// Return the state of an object that exists and has data version
    /// `version`.
    pub fn of(version: Option<&'a str>) -> Self {
        version.map_or(Before::NotRecorded, Before::Version)
    }

    /// Return what `manifests`, the objects before the deploy, say of each
    /// object.
    pub fn in_manifests(
        manifests: impl IntoIterator<Item = &'a Value>,
    ) -> impl Fn(&ResourceId) -> Before<'a> {
        let versions: HashMap<ResourceId, Option<&str>> = manifests
            .into_iter()
            .map(|m| (ResourceId::from_value(m), data_version(m)))
            .collect();
        move |id| {
            versions
                .get(id)
                .map_or(Before::NoObject, |version| Before::of(*version))
        }
    }
}

impl PackageDiff {
    /// Set `data_version_changes` from the objects this diff writes. `new`
    /// holds the manifests of the new build, and `before` says which data
    /// version each object has before the deploy.
    ///
    /// An object with a version on one side only is listed when more than
    /// its metadata changes, because its software may change with it. The
    /// deploy records the build's version, so the next one compares with it.
    /// An object that comes from another package instance or from outside
    /// Kix shows as added, so nothing tells whether its content changes, and
    /// it counts as changed. An object whose replace deletes its data is
    /// left out. Set `replaces` first.
    pub fn set_data_version_changes<'a>(
        &mut self,
        new: impl IntoIterator<Item = &'a Value>,
        before: impl Fn(&ResourceId) -> Before<'a>,
    ) {
        let emptied: HashSet<&str> = self
            .replaces
            .iter()
            .filter(|r| r.loses_data)
            .map(|r| r.resource.as_str())
            .collect();
        // Whether more than the metadata changes, for each object the diff
        // writes.
        let added = self
            .shown
            .writes
            .iter()
            .filter(|(_, (_, change))| *change == WriteChange::Added)
            .map(|((id, _), _)| (id, true));
        let modified = self
            .changed
            .iter()
            .chain(&self.cluster_level)
            .flat_map(|c| &c.resource_diffs)
            .map(|(id, diffs)| {
                let content = diffs.iter().any(|d| !d.path.starts_with("$.metadata"));
                (id, content)
            });
        let written: HashMap<&ResourceId, bool> = added.chain(modified).collect();
        let mut upgrades: Vec<DataVersionChange> = new
            .into_iter()
            .filter_map(|manifest| {
                let to = data_version(manifest);
                let id = ResourceId::from_value(manifest);
                let content_changes = *written.get(&id)?;
                let from = match before(&id) {
                    Before::Version(from) => Some(from),
                    Before::NotRecorded => None,
                    Before::NoObject => return None,
                };
                let listed = match (from, to) {
                    (Some(from), Some(to)) => is_newer(to, from),
                    (None, None) => false,
                    (Some(_), None) | (None, Some(_)) => content_changes,
                };
                let resource = id.display_id();
                (listed && !emptied.contains(resource.as_str())).then(|| DataVersionChange {
                    instance: slot_or_name(manifest, &id),
                    resource,
                    from: from.map(Into::into),
                    to: to.map(Into::into),
                })
            })
            .collect();
        upgrades.sort();
        self.data_version_changes = upgrades;
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;
    use crate::manifest::keys;
    use crate::plan::document::Replaced;
    use crate::plan::fixtures::{diff_of, h, stamped};

    /// Return the Deployment `store` of package `app/db` with `replicas`,
    /// `image`, and data version `version`.
    fn store(replicas: u32, image: &str, version: Option<&str>) -> Value {
        let spec = json!({"replicas": replicas, "image": image});
        let hash = h(&format!(
            "{replicas}{}{}",
            image.replace('.', ""),
            version.unwrap_or_default().replace('.', "")
        ));
        let mut m = stamped("Deployment", "app", "store", ("app", "db"), &hash, spec);
        if let Some(version) = version {
            m["metadata"]["annotations"][keys::DATA_VERSION] = json!(version);
        }
        m
    }

    /// Return the versions a deploy of `new` over `old` lists.
    fn upgrades(old: &Value, new: &Value) -> Vec<(Option<String>, Option<String>)> {
        let mut diff = diff_of(std::slice::from_ref(old), std::slice::from_ref(new));
        diff.set_data_version_changes([new], Before::in_manifests([old]));
        diff.data_version_changes
            .into_iter()
            .map(|u| (u.from, u.to))
            .collect()
    }

    #[test]
    fn a_newer_version_is_listed_with_both_versions() {
        let (old, new) = (
            store(1, "2.15", Some("2.15.5")),
            store(1, "2.16", Some("2.16.0")),
        );
        let mut diff = diff_of(std::slice::from_ref(&old), std::slice::from_ref(&new));
        diff.set_data_version_changes([&new], Before::in_manifests([&old]));
        assert_eq!(
            diff.data_version_changes,
            [DataVersionChange {
                resource: "Deployment/store@app".into(),
                instance: "app/db".into(),
                from: Some("2.15.5".into()),
                to: Some("2.16.0".into()),
            }]
        );
        assert!(
            upgrades(&new, &old).is_empty(),
            "going back is not an upgrade"
        );
    }

    #[test]
    fn a_change_that_keeps_the_version_is_not_listed() {
        let old = store(1, "2.16", Some("2.16.0"));
        assert!(upgrades(&old, &store(3, "2.16", Some("2.16.0"))).is_empty());
        assert!(upgrades(&old, &store(1, "2.16-r1", Some("2.16"))).is_empty());
        assert!(upgrades(&old, &old).is_empty());
    }

    /// The build before the package set a data version recorded none. The
    /// first deploy that changes the spec says so once, whatever it changes,
    /// and the one after it compares with the version that deploy recorded.
    #[test]
    fn a_version_that_was_not_recorded_is_listed_once() {
        let old = store(1, "2.15", None);
        let image = store(1, "2.16", Some("2.16.0"));
        let replicas = store(3, "2.15", Some("2.15.5"));
        assert_eq!(upgrades(&old, &image), [(None, Some("2.16.0".into()))]);
        assert_eq!(upgrades(&old, &replicas), [(None, Some("2.15.5".into()))]);

        assert!(upgrades(&image, &store(3, "2.16", Some("2.16.0"))).is_empty());
        assert!(upgrades(&replicas, &store(5, "2.15", Some("2.15.5"))).is_empty());
        assert_eq!(
            upgrades(&replicas, &image),
            [(Some("2.15.5".into()), Some("2.16.0".into()))]
        );
    }

    /// A rollback to a build from before the package set a data version may
    /// take the data back, and no version says whether it does.
    #[test]
    fn a_build_without_a_version_is_listed_when_the_object_has_one() {
        let new = store(1, "2.16", Some("2.16.0"));
        assert_eq!(
            upgrades(&new, &store(1, "2.15", None)),
            [(Some("2.16.0".into()), None)]
        );
        assert!(upgrades(&new, &store(1, "2.16", None)).is_empty());
        assert!(upgrades(&store(1, "2.15", None), &store(1, "2.16", None)).is_empty());
    }

    /// A deploy that only adds the data version does not change the
    /// software.
    #[test]
    fn a_version_added_to_an_unchanged_spec_is_not_listed() {
        assert!(upgrades(&store(1, "2.16", None), &store(1, "2.16", Some("2.16.0"))).is_empty());
    }

    /// An object that moves to another package instance is added there, and
    /// it is still the same object with the same data.
    #[test]
    fn an_object_that_moves_to_another_instance_is_listed() {
        let old = store(1, "2.15", Some("2.15.5"));
        let mut new = store(1, "2.16", Some("2.16.0"));
        new["metadata"]["annotations"][keys::PACKAGE] = json!("db-two");
        assert_eq!(
            upgrades(&old, &new),
            [(Some("2.15.5".into()), Some("2.16.0".into()))]
        );
    }

    /// The live object can be ahead of the build that was deployed last,
    /// after a deploy that failed later, or gone.
    #[test]
    fn the_state_before_the_deploy_decides() {
        let (old, new) = (
            store(1, "2.15", Some("2.15")),
            store(1, "2.16", Some("2.16")),
        );
        let listed = |before: Before<'static>| {
            let mut diff = diff_of(std::slice::from_ref(&old), std::slice::from_ref(&new));
            diff.set_data_version_changes([&new], |_| before);
            diff.data_version_changes.len()
        };
        assert_eq!(listed(Before::Version("2.15")), 1);
        assert_eq!(listed(Before::Version("2.16")), 0);
        assert_eq!(listed(Before::NoObject), 0);
    }

    #[test]
    fn an_object_whose_replace_deletes_its_data_is_not_listed() {
        let (old, new) = (
            store(1, "2.15", Some("2.15")),
            store(1, "2.16", Some("2.16")),
        );
        let listed = |loses_data: bool| {
            let mut diff = diff_of(std::slice::from_ref(&old), std::slice::from_ref(&new));
            diff.replaces = vec![Replaced {
                resource: "Deployment/store@app".into(),
                fields: vec!["spec.selector".into()],
                owned: crate::manifest::fixed::Owned::Deleted,
                loses_data,
                claims_unchanged: false,
                held_fields: Vec::new(),
            }];
            diff.set_data_version_changes([&new], Before::in_manifests([&old]));
            diff.data_version_changes.len()
        };
        assert_eq!(listed(false), 1);
        assert_eq!(listed(true), 0);
    }
}
