//! Core manifest types.

use serde::{Deserialize, Serialize};

/// Sentinel namespace value for cluster-scoped resources.
pub const CLUSTER_SCOPED: &str = "_cluster";

/// Return whether `manifest` is a core Kubernetes `v1/Secret`.
///
/// Kix redacts secret values based on this check. Custom resources in other API
/// groups whose kind happens to be `Secret` are not redacted.
pub fn is_secret(manifest: &serde_json::Value) -> bool {
    super::kinds::GroupKind::of_manifest(manifest) == super::kinds::SECRET
}

/// Return whether the manifest's API group is one whose kinds Kix knows: a
/// [`BUILTIN_GROUPS`] entry, a [`KNOWN_CRD_GROUPS`] entry, or Kix's own
/// group. Kix decides whether such an object holds data from its shape. Any
/// other object is a custom resource, whose CRD declaration says.
pub fn is_known_api(manifest: &serde_json::Value) -> bool {
    let group = manifest_group(manifest);
    BUILTIN_GROUPS.contains(&group)
        || KNOWN_CRD_GROUPS.contains(&group)
        || group == super::keys::GROUP
}

/// Return whether a stock Kubernetes API server serves the manifest's API
/// group, so its kinds are Go types rather than custom resources.
pub fn is_builtin_api(manifest: &serde_json::Value) -> bool {
    BUILTIN_GROUPS.contains(&manifest_group(manifest))
}

fn manifest_group(manifest: &serde_json::Value) -> &str {
    api_group(
        manifest
            .get("apiVersion")
            .and_then(serde_json::Value::as_str)
            .unwrap_or(""),
    )
}

/// API groups a stock Kubernetes API server serves with nothing installed,
/// the core group `""` among them. The library reads the same list from
/// `kix/lib/core/api-groups.json`, and a test in `cluster/migrate.rs` checks
/// that the two agree.
pub const BUILTIN_GROUPS: &[&str] = &[
    "",
    "admissionregistration.k8s.io",
    "apiextensions.k8s.io",
    "apiregistration.k8s.io",
    "apps",
    "authentication.k8s.io",
    "authorization.k8s.io",
    "autoscaling",
    "batch",
    "certificates.k8s.io",
    "coordination.k8s.io",
    "discovery.k8s.io",
    "events.k8s.io",
    "flowcontrol.apiserver.k8s.io",
    "internal.apiserver.k8s.io",
    "networking.k8s.io",
    "node.k8s.io",
    "policy",
    "rbac.authorization.k8s.io",
    "resource.k8s.io",
    "scheduling.k8s.io",
    "storage.k8s.io",
    "storagemigration.k8s.io",
];

/// API groups that CRDs serve but whose kinds Kix knows itself, as
/// `knownCrdGroups` in `kix/lib/core/api-groups.json`.
pub const KNOWN_CRD_GROUPS: &[&str] = &["gateway.networking.k8s.io", "snapshot.storage.k8s.io"];

/// Return the API group of `api_version`: `"apps"` for `apps/v1`, and `""`
/// for the core group's `v1`.
pub fn api_group(api_version: &str) -> &str {
    api_version.split_once('/').map_or("", |(group, _)| group)
}

/// Return `kind` with API group `group`, as `kubectl` writes it:
/// `"Job.batch"`, or `"ConfigMap"` for the core group.
pub fn qualified_kind(group: &str, kind: &str) -> String {
    if group.is_empty() {
        kind.to_string()
    } else {
        format!("{kind}.{group}")
    }
}

/// Unique identifier for a K8s resource.
///
/// The API group is part of the identity, because two groups can serve a
/// kind of one name (`Job` in `batch` and in `batch.volcano.sh`).
// `group` is the last field so that ids sort by kind, namespace, and name
// first.
#[derive(
    Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize, schemars::JsonSchema,
)]
pub struct ResourceId {
    pub kind: String,
    pub namespace: String, // "_cluster" for cluster-scoped
    pub name: String,
    /// The API group, `""` for the core group. JSON leaves out the core
    /// group, so JSON written before the id carried a group reads as it.
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub group: String,
}

impl ResourceId {
    /// Return the id of the object `name` of `kind` in API group `group`
    /// (`""` for the core group) and `namespace` ([`CLUSTER_SCOPED`] for a
    /// cluster-scoped object).
    pub fn new(group: &str, kind: &str, namespace: &str, name: &str) -> Self {
        ResourceId {
            group: group.to_string(),
            kind: kind.to_string(),
            namespace: namespace.to_string(),
            name: name.to_string(),
        }
    }

    /// Extract a ResourceId from a manifest JSON value.
    pub fn from_value(doc: &serde_json::Value) -> Self {
        ResourceId {
            group: api_group(
                doc.pointer("/apiVersion")
                    .and_then(|v| v.as_str())
                    .unwrap_or(""),
            )
            .to_string(),
            kind: doc
                .pointer("/kind")
                .and_then(|v| v.as_str())
                .unwrap_or("Unknown")
                .to_string(),
            namespace: doc
                .pointer("/metadata/namespace")
                .and_then(|v| v.as_str())
                .unwrap_or(CLUSTER_SCOPED)
                .to_string(),
            name: doc
                .pointer("/metadata/name")
                .and_then(|v| v.as_str())
                .unwrap_or("unknown")
                .to_string(),
        }
    }

    /// Parse from flat filename format: `{ns}--{name}-{kind}.yaml`
    ///
    /// The kind is the last `-`-separated segment before `.yaml`, lowercased in the filename.
    pub(crate) fn from_filename(filename: &str) -> Option<Self> {
        let stem = filename.strip_suffix(".yaml")?;
        let (namespace, rest) = stem.split_once("--")?;
        let (name, kind) = rest.rsplit_once('-')?;
        if namespace.is_empty() || name.is_empty() || kind.is_empty() {
            return None;
        }
        Some(ResourceId {
            group: String::new(),
            kind: kind.to_string(),
            namespace: namespace.to_string(),
            name: name.to_string(),
        })
    }

    /// Parse from nested path format: namespace directory + `{name}-{kind}.yaml` filename.
    pub(crate) fn from_nested_path(ns_dir: &str, filename: &str) -> Option<Self> {
        let stem = filename.strip_suffix(".yaml")?;
        let (name, kind) = stem.rsplit_once('-')?;
        if ns_dir.is_empty() || name.is_empty() || kind.is_empty() {
            return None;
        }
        Some(ResourceId {
            group: String::new(),
            kind: kind.to_string(),
            namespace: ns_dir.to_string(),
            name: name.to_string(),
        })
    }

    /// Return the id's API group and kind.
    pub fn group_kind(&self) -> super::kinds::GroupKind<'_> {
        super::kinds::GroupKind::new(&self.group, &self.kind)
    }

    /// Return `"Kind.group/name@namespace"` without escaping control
    /// characters. The group is left out for the core group (`"ConfigMap/name@namespace"`)
    /// and the namespace for a cluster-scoped object (`"Kind.group/name"`), so
    /// two different ids never give one string. Use `Display` for
    /// user-facing output.
    pub fn display_id(&self) -> String {
        let kind = qualified_kind(&self.group, &self.kind);
        if self.namespace == CLUSTER_SCOPED {
            format!("{kind}/{}", self.name)
        } else {
            format!("{kind}/{}@{}", self.name, self.namespace)
        }
    }
}

/// Format the id as [`ResourceId::display_id`] does, passing each segment
/// through [`crate::text::printable`].
impl std::fmt::Display for ResourceId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        use crate::text::printable;
        write!(
            f,
            "{}/{}",
            printable(&qualified_kind(&self.group, &self.kind)),
            printable(&self.name)
        )?;
        if self.namespace != CLUSTER_SCOPED {
            write!(f, "@{}", printable(&self.namespace))?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn from_value_full() {
        let doc = serde_json::json!({
            "kind": "Service",
            "metadata": {
                "name": "my-svc",
                "namespace": "default"
            }
        });
        let rid = ResourceId::from_value(&doc);
        assert_eq!(rid.kind, "Service");
        assert_eq!(rid.name, "my-svc");
        assert_eq!(rid.namespace, "default");
    }

    #[test]
    fn from_value_cluster_scoped() {
        let doc = serde_json::json!({
            "kind": "ClusterRole",
            "metadata": { "name": "admin" }
        });
        let rid = ResourceId::from_value(&doc);
        assert_eq!(rid.namespace, CLUSTER_SCOPED);
    }

    #[test]
    fn display_namespaced() {
        let rid = ResourceId {
            group: String::new(),
            kind: "deployment".into(),
            namespace: "kube-system".into(),
            name: "coredns".into(),
        };
        assert_eq!(rid.to_string(), "deployment/coredns@kube-system");
    }

    /// Two names that look alike show differently.
    #[test]
    fn display_flags_hidden_characters() {
        let rid = ResourceId {
            group: String::new(),
            kind: "ClusterRoleBinding".into(),
            namespace: CLUSTER_SCOPED.into(),
            name: "cluster-admin\u{200b}".into(),
        };
        assert_eq!(rid.to_string(), "ClusterRoleBinding/cluster-admin⟨U+200B⟩");
        assert_eq!(rid.display_id(), "ClusterRoleBinding/cluster-admin\u{200b}");
    }

    /// The id takes its group from `apiVersion`, and two groups that serve
    /// one kind name give two ids.
    #[test]
    fn from_value_takes_the_group_from_the_api_version() {
        let job = |api_version: &str| {
            ResourceId::from_value(&serde_json::json!({
                "apiVersion": api_version,
                "kind": "Job",
                "metadata": { "name": "x", "namespace": "app" },
            }))
        };
        assert_eq!(job("batch/v1").group, "batch");
        assert_eq!(job("v1").group, "");
        assert_ne!(job("batch/v1"), job("batch.volcano.sh/v1alpha1"));
        assert_eq!(job("batch/v1"), job("batch/v2"));
    }

    /// JSON leaves out the core group, and JSON without a group, as written
    /// before ids carried one, reads as the core group.
    #[test]
    fn json_leaves_out_the_core_group() {
        let core = serde_json::json!({ "kind": "ConfigMap", "namespace": "app", "name": "c" });
        let rid: ResourceId = serde_json::from_value(core.clone()).unwrap();
        assert_eq!(rid.group, "");
        assert_eq!(serde_json::to_value(&rid).unwrap(), core);
        let job = ResourceId {
            group: "batch".into(),
            ..rid
        };
        assert_eq!(serde_json::to_value(&job).unwrap()["group"], "batch");
    }

    #[test]
    fn from_filename_basic() {
        let rid = ResourceId::from_filename("kube-system--coredns-deployment.yaml").unwrap();
        assert_eq!(rid.namespace, "kube-system");
        assert_eq!(rid.name, "coredns");
        assert_eq!(rid.kind, "deployment");
    }
}
