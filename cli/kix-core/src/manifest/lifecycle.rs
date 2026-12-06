//! Classify manifests by their deployment lifecycle role.
//!
//! A Kix build contains three categories of objects with distinct lifecycle rules:
//!
//! - **Desired** state: workloads and supporting resources. Change detection
//!   diffs them, the scheduler applies them, and pruning deletes any that leave
//!   the build.
//! - **Markers**: `PackageInstance` objects with `kix.run/mode: import`. They
//!   describe an external resource that Kix does not render (such as a
//!   pre-installed `StorageClass` or an out-of-band `Secret`). Readiness polls
//!   the referenced object instead of the marker.
//! - **Records**: the `Activation` resource, one per deploy, recording which
//!   build is live. Its lifecycle is managed by `finalize` and `kix gc`
//!   (superseding older records) rather than by pruning. Because its name
//!   includes the build's identity hash, change detection matches it like any
//!   other resource (an unchanged build is a `Skip`) but never marks an older
//!   `Activation` as a prunable orphan.
//!
//! Both are Kix's kinds only in Kix's API group, or in a group Kix used
//! before (`legacy_domain::DOMAINS`), which a build from before the move
//! still holds until loading upgrades it. Another group may serve a kind of
//! the same name, such as Crossplane's `Activation`, and that is an object
//! like any other.
//!
//! All classification goes through this module; no other module may compare a
//! kind string directly to `"Activation"` or `"PackageInstance"` (enforced by a
//! test in this module).

use crate::manifest::keys;
use crate::manifest::kinds::{self, GroupKind};
use crate::manifest::types::ResourceId;
use serde_json::Value;

/// The kind of the deploy record.
pub const RECORD_KIND: &str = "Activation";
/// The kind that carries import markers (and, without the mode annotation,
/// ordinary package instance records that are desired state like any other).
pub const PACKAGE_INSTANCE_KIND: &str = "PackageInstance";
/// The mode value that marks an import.
pub(crate) const IMPORT_MODE: &str = "import";

/// Activation phase values (stored in status.phase).
pub const PHASE_QUEUED: &str = "Queued";
pub const PHASE_ACTIVE: &str = "Active";
pub const PHASE_SUPERSEDED: &str = "Superseded";
pub const PHASE_DEPLOYING: &str = "Deploying";
/// Deploy completed but some resources failed to apply or become ready.
/// Treated as the "current state" for diffing/drift purposes: the next deploy
/// must be able to find this CR to compute a meaningful plan.
pub const PHASE_DEGRADED: &str = "Degraded";
/// The deploy stopped before it could finalize: cancelled, a node failed under
/// a Stop policy, discovery broke, or the process died and something later
/// marked the record.
///
/// Terminal and never a current state.
/// [`Records::active`](crate::cluster::activation::Records::active) must not
/// return one: a half-applied closure is not what the cluster is running, and
/// diffing against it would compute every object only the still-Active closure
/// has as an orphan. The next deploy reads it only as an extra baseline, to
/// re-apply what it may have changed and prune what it left behind, and
/// supersedes it once that plan finalizes.
pub const PHASE_FAILED: &str = "Failed";
/// A deploy with `--only` applied every object it selected and stopped,
/// leaving the rest of the build for a later deploy. `status.partial` names
/// the instances it applied.
///
/// Never a current state, for the same reason as [`PHASE_FAILED`]. The next
/// plan folds the record's build into its baseline as it does for a
/// `Failed` record, and the deploy that finalizes supersedes it.
pub const PHASE_PARTIAL: &str = "Partial";

/// How kix treats a manifest. See the module docs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Lifecycle {
    /// Diffed, applied, pruned.
    Desired,
    /// Applied; readiness verifies the object it describes; never pruned
    /// by content (it has no content of its own).
    Marker,
    /// Applied once at the end of a deploy; superseded, never pruned.
    Record,
}

impl Lifecycle {
    /// Return whether an object of this lifecycle role can be pruned when it
    /// leaves the build. Only desired resources and markers are prunable;
    /// `Activation` records are superseded instead.
    pub fn prunable(self) -> bool {
        !matches!(self, Lifecycle::Record)
    }
}

/// Classify a resource from its API group and kind and its `kix.run/mode`
/// annotation.
pub fn classify(kind: GroupKind<'_>, mode: Option<&str>) -> Lifecycle {
    if is_record_kind(kind) {
        Lifecycle::Record
    } else if is_package_instance_kind(kind) && mode == Some(IMPORT_MODE) {
        Lifecycle::Marker
    } else {
        Lifecycle::Desired
    }
}

/// Return whether `group` is Kix's API group or one Kix used before.
fn is_kix_group(group: &str) -> bool {
    group == keys::GROUP || crate::legacy_domain::DOMAINS.contains(&group)
}

/// Return whether `kind` is the deploy record's group and kind.
pub fn is_record_kind(kind: GroupKind<'_>) -> bool {
    kind.kind == RECORD_KIND && is_kix_group(kind.group)
}

/// Return whether `kind` is the group and kind of Kix's package instances
/// and import markers.
pub fn is_package_instance_kind(kind: GroupKind<'_>) -> bool {
    kind.kind == PACKAGE_INSTANCE_KIND && is_kix_group(kind.group)
}

/// Return whether `manifest` is one of Kix's `PackageInstance` objects: a
/// package instance or an import marker.
pub fn is_package_instance(manifest: &Value) -> bool {
    is_package_instance_kind(GroupKind::of_manifest(manifest))
}

/// Classify a rendered manifest.
pub fn lifecycle_of(manifest: &Value) -> Lifecycle {
    let mode = manifest
        .pointer("/metadata/annotations")
        .and_then(|a| a.get(keys::MODE))
        .and_then(Value::as_str);
    classify(GroupKind::of_manifest(manifest), mode)
}

/// Return whether `manifest` is the deploy record (`Activation`).
pub fn is_record(manifest: &Value) -> bool {
    lifecycle_of(manifest) == Lifecycle::Record
}

/// Return whether `manifest` is an import marker.
pub fn is_marker(manifest: &Value) -> bool {
    lifecycle_of(manifest) == Lifecycle::Marker
}

/// Return whether a deploy writes an object for the build manifest
/// `manifest`. It writes one for every manifest but an import marker, which
/// stands for an object Kix does not make. This is the one definition of the
/// objects a build makes on the cluster: whatever compares a build with live
/// objects or records reads it, through [`made_by`].
pub fn makes(manifest: &Value) -> bool {
    !is_marker(manifest)
}

/// Return the objects the build manifests `manifests` make on the cluster
/// ([`makes`]).
pub fn made_by<'a>(
    manifests: impl IntoIterator<Item = &'a Value>,
) -> impl Iterator<Item = crate::manifest::types::ResourceId> {
    manifests
        .into_iter()
        .filter(|m| makes(m))
        .map(crate::manifest::types::ResourceId::from_value)
}

/// Return the deploy record in `manifests`, if present.
pub fn record_of(manifests: &[Value]) -> Option<&Value> {
    manifests.iter().find(|m| is_record(m))
}

/// Return whether `kind` is a Kix-internal bookkeeping kind (`Activation` or
/// `PackageInstance` in Kix's group) that `kix export` omits without
/// `--with-kix-metadata`.
pub fn is_kix_internal_kind(kind: GroupKind<'_>) -> bool {
    is_record_kind(kind) || is_package_instance_kind(kind)
}

/// Return whether `kind` is reported as an orphan when it leaves the build but
/// never deleted automatically (core `Namespace` and
/// `apiextensions.k8s.io` `CustomResourceDefinition`).
///
/// Deleting a `Namespace` deletes every object inside it, and deleting a
/// `CustomResourceDefinition` deletes every custom resource of that kind across
/// the cluster, including resources Kix does not manage. Deploy pruning, all
/// `kix gc` modes, and operator teardown consult this predicate and leave
/// deletion to an explicit `kubectl delete`.
pub fn never_pruned(kind: GroupKind<'_>) -> bool {
    matches!(kind, kinds::NAMESPACE | kinds::CUSTOM_RESOURCE_DEFINITION)
}

/// Why prune leaves an orphan on the cluster under every prune policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NeverPruned {
    /// Kix never deletes its kind ([`never_pruned`]).
    Kind,
    /// Its package set `whenRemoved = "keep"` on it.
    Declared,
}

/// The objects whose package set `whenRemoved = "keep"` on them, by group,
/// kind, namespace, and name.
///
/// A build's manifests carry the choice in [`keys::WHEN_REMOVED`], and a
/// revision records it for each object, so a deploy, a plan, and `kix gc`
/// read it from whichever they hold.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct KeptWhenRemoved(std::collections::BTreeSet<ResourceId>);

impl KeptWhenRemoved {
    /// Return the objects of `manifests` that carry [`keys::WHEN_REMOVED`].
    pub fn of_manifests<'a>(manifests: impl IntoIterator<Item = &'a Value>) -> KeptWhenRemoved {
        KeptWhenRemoved(
            manifests
                .into_iter()
                .filter(|m| keeps(m))
                .map(ResourceId::from_value)
                .collect(),
        )
    }

    /// Add `rid` to the set.
    pub fn insert(&mut self, rid: ResourceId) {
        self.0.insert(rid);
    }

    /// Add every object of `other` to the set.
    pub fn extend(&mut self, other: &KeptWhenRemoved) {
        self.0.extend(other.0.iter().cloned());
    }

    /// Return whether `rid`'s package set `whenRemoved = "keep"` on it.
    pub fn contains(&self, rid: &ResourceId) -> bool {
        self.0.contains(rid)
    }

    /// Return why prune never deletes the orphan `rid`, or `None` when a
    /// prune may delete it.
    pub fn never_pruned(&self, rid: &ResourceId) -> Option<NeverPruned> {
        if never_pruned(rid.group_kind()) {
            Some(NeverPruned::Kind)
        } else if self.0.contains(rid) {
            Some(NeverPruned::Declared)
        } else {
            None
        }
    }

    /// Split `rids` into `(delete, kept)`, keeping each list's order. `kept`
    /// holds the objects [`KeptWhenRemoved::never_pruned`] names.
    pub fn split_kept(&self, rids: Vec<ResourceId>) -> (Vec<ResourceId>, Vec<ResourceId>) {
        let (kept, delete) = rids
            .into_iter()
            .partition(|rid| self.never_pruned(rid).is_some());
        (delete, kept)
    }
}

/// Return whether `manifest` carries `kix.run/when-removed: keep`.
pub fn keeps(manifest: &Value) -> bool {
    keys::get(manifest, keys::WHEN_REMOVED) == Some(keys::WHEN_REMOVED_KEEP)
}

/// Return whether `manifest` is the CustomResourceDefinition of Activation or
/// PackageInstance.
///
/// Builds of earlier releases carry these two definitions. The Kix program
/// installs them now (`cluster::own_crds` in `kix-lib`), so every loaded
/// build, live sweep, snapshot, and record of what a deploy made leaves them
/// out. That covers revisions, the conversion of an older record, and the
/// objects `kix status` expects. Without that, a build from before the
/// change would put them back on a rollback, every plan would list them as
/// left behind, and `kix status` would report them missing.
pub fn is_kix_crd(manifest: &Value) -> bool {
    is_kix_crd_named(
        GroupKind::of_manifest(manifest),
        manifest.pointer("/metadata/name").and_then(Value::as_str),
    )
}

/// Return whether `kind` and `name` name a definition [`is_kix_crd`] matches.
pub fn is_kix_crd_named(kind: GroupKind<'_>, name: Option<&str>) -> bool {
    kind == kinds::CUSTOM_RESOURCE_DEFINITION
        && matches!(
            name,
            Some(keys::ACTIVATIONS_CRD | keys::PACKAGE_INSTANCES_CRD)
        )
}

#[cfg(test)]
mod kix_crd_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_the_two_record_definitions_match() {
        let crd = |name: &str| {
            json!({"apiVersion": "apiextensions.k8s.io/v1", "kind": "CustomResourceDefinition",
                "metadata": {"name": name}})
        };
        assert!(is_kix_crd(&crd(keys::ACTIVATIONS_CRD)));
        assert!(is_kix_crd(&crd(keys::PACKAGE_INSTANCES_CRD)));
        assert!(!is_kix_crd(&crd("widgets.example.com")));
        let record = json!({"apiVersion": keys::API_VERSION, "kind": RECORD_KIND,
            "metadata": {"name": keys::ACTIVATIONS_CRD}});
        assert!(!is_kix_crd(&record));
    }
}

#[cfg(test)]
mod never_pruned_tests {
    use crate::manifest::kinds::{self, GroupKind};

    #[test]
    fn namespaces_and_crds_are_kept() {
        assert!(super::never_pruned(kinds::NAMESPACE));
        assert!(super::never_pruned(kinds::CUSTOM_RESOURCE_DEFINITION));
    }

    #[test]
    fn ordinary_kinds_are_pruned() {
        for kind in [
            kinds::DEPLOYMENT,
            kinds::SERVICE,
            kinds::CONFIG_MAP,
            kinds::SECRET,
            GroupKind::new("stackgres.io", "SGCluster"),
        ] {
            assert!(!super::never_pruned(kind), "{kind:?} should be prunable");
        }
    }

    /// A custom resource named like a protected kind is pruned as usual.
    #[test]
    fn a_custom_kind_of_a_protected_name_is_pruned() {
        assert!(!super::never_pruned(GroupKind::new(
            "example.com",
            "Namespace"
        )));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// Only `kix.run/when-removed: keep` marks an object kept when removed,
    /// and a never-pruned kind answers before the declaration.
    #[test]
    fn kept_when_removed_reads_the_annotation() {
        let object = |name: &str, value: Option<&str>| {
            let mut v = json!({
                "apiVersion": "v1",
                "kind": "ConfigMap",
                "metadata": { "name": name, "namespace": "app" },
            });
            if let Some(value) = value {
                v["metadata"]["annotations"] = json!({ keys::WHEN_REMOVED: value });
            }
            v
        };
        let manifests = [
            object("kept", Some(keys::WHEN_REMOVED_KEEP)),
            object("other", Some("delete")),
            object("plain", None),
        ];
        let keep = KeptWhenRemoved::of_manifests(&manifests);
        let rid = |name: &str| ResourceId::new("", "ConfigMap", "app", name);
        assert_eq!(keep.never_pruned(&rid("kept")), Some(NeverPruned::Declared));
        assert_eq!(keep.never_pruned(&rid("other")), None);
        assert_eq!(keep.never_pruned(&rid("plain")), None);
        let ns = ResourceId::new(
            "",
            "Namespace",
            crate::manifest::types::CLUSTER_SCOPED,
            "app",
        );
        assert_eq!(keep.never_pruned(&ns), Some(NeverPruned::Kind));
    }

    fn m(kind: &str, mode: Option<&str>) -> Value {
        let api_version = match kind {
            RECORD_KIND | PACKAGE_INSTANCE_KIND => keys::API_VERSION,
            _ => "v1",
        };
        let mut v = json!({ "apiVersion": api_version, "kind": kind, "metadata": { "name": "x" } });
        if let Some(mode) = mode {
            v["metadata"]["annotations"] = json!({ keys::MODE: mode });
        }
        v
    }

    #[test]
    fn table() {
        assert_eq!(lifecycle_of(&m("Activation", None)), Lifecycle::Record);
        assert_eq!(
            lifecycle_of(&m("Activation", Some("import"))),
            Lifecycle::Record
        );
        assert_eq!(
            lifecycle_of(&m("PackageInstance", Some("import"))),
            Lifecycle::Marker
        );
        assert_eq!(
            lifecycle_of(&m("PackageInstance", None)),
            Lifecycle::Desired
        );
        assert_eq!(
            lifecycle_of(&m("PackageInstance", Some("normal"))),
            Lifecycle::Desired
        );
        assert_eq!(
            lifecycle_of(&m("Deployment", Some("import"))),
            Lifecycle::Desired
        );
        assert_eq!(lifecycle_of(&json!({})), Lifecycle::Desired);
        assert!(!Lifecycle::Record.prunable());
        assert!(Lifecycle::Marker.prunable());
        assert!(Lifecycle::Desired.prunable());
    }

    #[test]
    fn split_and_find() {
        let set = vec![
            m("Deployment", None),
            m("Activation", None),
            m("PackageInstance", Some("import")),
        ];
        assert_eq!(
            record_of(&set).map(|r| r["kind"].as_str().unwrap()),
            Some("Activation")
        );
        assert_eq!(set.iter().filter(|m| is_record(m)).count(), 1);
        assert!(is_kix_internal_kind(GroupKind::new(
            keys::GROUP,
            PACKAGE_INSTANCE_KIND
        )));
        assert!(!is_kix_internal_kind(GroupKind::new("", "Deployment")));
    }

    /// Another group's `Activation` or `PackageInstance`, such as
    /// Crossplane's `Activation`, is an object like any other.
    #[test]
    fn another_groups_record_and_instance_kinds_are_desired() {
        let foreign = |kind: &str, mode: Option<&str>| {
            let mut v = m(kind, mode);
            v["apiVersion"] = json!("ssm.aws.upbound.io/v1beta1");
            v
        };
        assert_eq!(
            lifecycle_of(&foreign("Activation", None)),
            Lifecycle::Desired
        );
        assert_eq!(
            lifecycle_of(&foreign("PackageInstance", Some("import"))),
            Lifecycle::Desired
        );
        assert!(!is_package_instance(&foreign("PackageInstance", None)));
        assert!(is_package_instance(&m("PackageInstance", None)));
        assert!(!is_kix_internal_kind(GroupKind::new(
            "ssm.aws.upbound.io",
            "Activation"
        )));
    }

    /// Verify that the record and marker kind strings (`"Activation"` and
    /// `"PackageInstance"`) are spelled only in this module; all other non-test
    /// code across the workspace must use `RECORD_KIND` and
    /// `PACKAGE_INSTANCE_KIND`.
    #[test]
    fn no_other_file_spells_the_record_or_marker_kind() {
        let lib_src = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let workspace = lib_src.parent().unwrap().parent().unwrap();
        let roots = [
            lib_src.clone(),
            workspace.join("kix").join("src"),
            workspace.join("kix-cli").join("src"),
            workspace.join("kix-operator").join("src"),
        ];
        let mut offenders = Vec::new();
        let mut scanned = 0usize;
        for root in roots {
            assert!(root.is_dir(), "scan root missing: {}", root.display());
            for path in rust_files(&root) {
                if path.ends_with("lifecycle.rs")
                    || path
                        .file_name()
                        .and_then(|n| n.to_str())
                        .is_some_and(|n| n == "tests.rs" || n.ends_with("_tests.rs"))
                {
                    continue;
                }
                scanned += 1;
                let text = std::fs::read_to_string(&path).unwrap();
                for (i, line) in text.lines().enumerate() {
                    if line.trim_start().starts_with("#[cfg(test)]") {
                        break;
                    }
                    let trimmed = line.trim_start();
                    if trimmed.starts_with("//") {
                        continue;
                    }
                    if line.contains("\"Activation\"") || line.contains("\"PackageInstance\"") {
                        offenders.push(format!("{}:{}: {}", path.display(), i + 1, line.trim()));
                    }
                }
            }
        }
        assert!(
            scanned > 50,
            "scan reached only {scanned} files; roots misresolved?"
        );
        assert!(
            offenders.is_empty(),
            "the record or marker kind is spelled outside manifest/lifecycle.rs:\n{}",
            offenders.join("\n")
        );
    }

    fn rust_files(root: &std::path::Path) -> Vec<std::path::PathBuf> {
        let mut out = Vec::new();
        let Ok(entries) = std::fs::read_dir(root) else {
            return out;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_dir() {
                out.extend(rust_files(&path));
            } else if path.extension().is_some_and(|e| e == "rs") {
                out.push(path);
            }
        }
        out
    }
}
