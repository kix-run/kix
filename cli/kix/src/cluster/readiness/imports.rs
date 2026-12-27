//! Readiness checks for import markers and resource expectations.

use std::time::Duration;

use kube::{
    api::{Api, DynamicObject, ListParams},
    client::Client,
    discovery::{ApiResource, Scope},
};
use serde_json::Value;
use tokio::time::Instant;

use super::super::cancel::CancelToken;
use super::super::errors::{FailureClass, classify};
use super::declared::{
    check_crd_ready, check_readiness, has_declared_readiness, is_immediate_kind, readiness_message,
    served_crd_versions, unserved_crd_versions,
};
use super::{
    CRD_AWAITING_DISCOVERY, POLL_INTERVAL, ReadinessError, ReadinessResult, crd_kind_served,
};
use crate::manifest::keys;
use crate::manifest::kinds::{self, GroupKind};

/// A resource described by an import marker. The CLI polls the cluster for
/// this resource and blocks dependents until it is present and ready, using the
/// same per-kind readiness checks as managed resources (for example, waiting
/// for `availableReplicas == spec.replicas` on `Deployment` resources). CRDs also
/// require `Established=True`, and `Secret` resources with `expected_keys`
/// verify that every declared key is present in `data`.
///
/// For namespaced kinds, the described resource is expected in the namespace
/// named by `kix.run/import-namespace`, or in the marker's own namespace when
/// the marker does not carry it. A platform that refuses writes to a
/// namespace, such as `kube-system` on GKE Autopilot, can then keep the marker
/// elsewhere.
#[derive(Debug, Clone)]
pub struct ImportTarget {
    /// Kubernetes kind of the expected resource (such as `"CustomResourceDefinition"`).
    pub kind: String,
    /// Kubernetes `apiVersion` (such as `"apiextensions.k8s.io/v1"` or `"v1"`).
    pub api_version: String,
    /// Name of the expected resource.
    pub name: String,
    /// Namespace of the expected resource. `None` for cluster-scoped kinds
    /// (currently `CustomResourceDefinition`). For namespaced kinds, this
    /// comes from `kix.run/import-namespace`, or else the marker's own
    /// `metadata.namespace`.
    pub namespace: Option<String>,
    /// For `Secret` imports, the set of keys expected in `data`, parsed from
    /// the comma-separated `kix.run/import-secret-keys` annotation. When empty,
    /// only Secret existence is checked.
    pub expected_keys: Vec<String>,
    /// For a CRD reference marker, the API versions declared in
    /// `kix.run/crd-served-versions`. Each version must appear in the live
    /// CRD's `spec.versions` with `served: true`. Empty for non-CRD imports.
    pub served_versions: Vec<String>,
    /// Whether it is enough that the resource exists, from
    /// `kix.run/import-wait-for: existence`. The deploy then does not wait
    /// for the resource to be ready.
    pub existence_only: bool,
}

impl ImportTarget {
    /// Return the API group and kind of the imported resource.
    pub fn group_kind(&self) -> GroupKind<'_> {
        GroupKind::new(
            crate::manifest::types::api_group(&self.api_version),
            &self.kind,
        )
    }

    /// Return the group, kind, namespace, and name of the imported object.
    pub fn resource_id(&self) -> crate::manifest::types::ResourceId {
        crate::manifest::types::ResourceId::new(
            crate::manifest::types::api_group(&self.api_version),
            &self.kind,
            self.namespace
                .as_deref()
                .unwrap_or(crate::manifest::types::CLUSTER_SCOPED),
            &self.name,
        )
    }
}

/// An import marker with missing or invalid annotations. Planning a deploy
/// rejects the build rather than deploying a marker whose checks would be
/// skipped.
#[derive(Debug, thiserror::Error)]
#[error("{marker}: {reason}")]
pub struct MalformedMarker {
    /// The marker identifier formatted as `PackageInstance <namespace>/<name>`.
    pub marker: String,
    pub reason: String,
}

/// Extract an [`ImportTarget`] from a manifest if it is a `PackageInstance`
/// import marker (`kix.run/mode: import`). Returns `Ok(None)` for non-markers
/// or for markers that lack a target kind or name.
///
/// A CRD reference marker carries `kix.run/crd-kind` and must also list at
/// least one version in `kix.run/crd-served-versions`, or this function returns
/// [`MalformedMarker`].
///
/// The target's namespace comes from `kix.run/import-namespace`, or else the
/// marker's own `metadata.namespace`, for namespaced kinds, or `None` for
/// `CustomResourceDefinition`.
pub fn import_target_from_manifest(
    manifest: &Value,
) -> Result<Option<ImportTarget>, MalformedMarker> {
    if !crate::manifest::lifecycle::is_marker(manifest) {
        return Ok(None);
    }
    let Some(annotations) = manifest.pointer("/metadata/annotations") else {
        return Ok(None);
    };
    let annotation = |key: &str| annotations.get(key).and_then(Value::as_str);

    let (Some(import_kind), Some(import_api_version), Some(import_name)) = (
        annotation(keys::IMPORT_KIND),
        annotation(keys::IMPORT_API_VERSION),
        annotation(keys::IMPORT_NAME),
    ) else {
        return Ok(None);
    };

    let namespace = if GroupKind::new(
        crate::manifest::types::api_group(import_api_version),
        import_kind,
    ) == kinds::CUSTOM_RESOURCE_DEFINITION
    {
        None
    } else {
        annotation(keys::IMPORT_NAMESPACE)
            .or_else(|| {
                manifest
                    .pointer("/metadata/namespace")
                    .and_then(Value::as_str)
            })
            .map(String::from)
    };

    // Parse comma-separated Secret keys. An empty list checks only that the
    // Secret exists.
    let expected_keys = annotations
        .get(keys::IMPORT_SECRET_KEYS)
        .and_then(Value::as_str)
        .map(|s| {
            s.split(',')
                .map(str::trim)
                .filter(|k| !k.is_empty())
                .map(String::from)
                .collect()
        })
        .unwrap_or_default();

    let served_versions = match annotation(keys::CRD_KIND) {
        None => Vec::new(),
        Some(crd_kind) => {
            let served: Vec<String> = annotation(keys::CRD_SERVED_VERSIONS)
                .unwrap_or("")
                .split(',')
                .map(str::trim)
                .filter(|v| !v.is_empty())
                .map(String::from)
                .collect();
            if served.is_empty() {
                return Err(MalformedMarker {
                    marker: format!(
                        "PackageInstance {}/{}",
                        manifest
                            .pointer("/metadata/namespace")
                            .and_then(Value::as_str)
                            .unwrap_or(""),
                        manifest
                            .pointer("/metadata/name")
                            .and_then(Value::as_str)
                            .unwrap_or("")
                    ),
                    reason: format!(
                        "CRD ref marker for {crd_kind} ({import_name}) lists no versions in {}. Builds from the Kix library before 2026-10-02 lack this field; rebuild and deploy (a rollback or the operator cannot apply this build).",
                        keys::CRD_SERVED_VERSIONS
                    ),
                });
            }
            served
        }
    };

    Ok(Some(ImportTarget {
        kind: import_kind.to_string(),
        api_version: import_api_version.to_string(),
        name: import_name.to_string(),
        namespace,
        expected_keys,
        served_versions,
        existence_only: annotation(keys::IMPORT_WAIT_FOR) == Some("existence"),
    }))
}

/// Poll the cluster for the described [`ImportTarget`] until it exists and
/// passes the same readiness checks as managed resources, or until the timeout
/// elapses.
///
/// Unlike [`super::wait_for_ready`], this does not require the target kind to
/// be in the discovery cache at the start of the deploy. It asks discovery
/// for the kind on each poll until discovery serves it, so it can wait for a
/// kind whose CRD an operator installs during the deploy.
pub(crate) async fn wait_for_import_target(
    client: &Client,
    target: &ImportTarget,
    timeout: Duration,
    cancel: &CancelToken,
    on_status: impl Fn(&str),
) -> Result<ReadinessResult, ReadinessError> {
    let mut api = None;
    let start = Instant::now();
    loop {
        if cancel.is_cancelled() {
            return Ok(ReadinessResult::Cancelled);
        }
        if api.is_none() {
            api = import_api(client, target).await?;
        }
        let status_msg: String = match &api {
            None => format!(
                "the API server does not serve {} kind {} yet",
                target.api_version, target.kind
            ),
            Some(api) => match api.get_opt(&target.name).await {
                Ok(Some(obj)) => {
                    if target.existence_only {
                        return Ok(ReadinessResult::Ready);
                    }
                    if target.group_kind() == kinds::CUSTOM_RESOURCE_DEFINITION {
                        if check_crd_ready(&obj.data) {
                            // Fail immediately if the live CRD does not serve a
                            // required API version.
                            let unserved =
                                unserved_crd_versions(&obj.data, &target.served_versions);
                            if !unserved.is_empty() {
                                let fix = "Correct version or servedVersions on the scope.mkCRDRef or mkImport crds entry that declares it.";
                                return Ok(ReadinessResult::ImportMismatch {
                                    missing_keys: Vec::new(),
                                    message: format!(
                                        "CustomResourceDefinition {} does not serve {} (serves {}). {fix}",
                                        target.name,
                                        unserved.join(", "),
                                        served_crd_versions(&obj.data).join(", ")
                                    ),
                                });
                            }
                            if crd_kind_served(client, &obj.data).await {
                                return Ok(ReadinessResult::Ready);
                            }
                            CRD_AWAITING_DISCOVERY.into()
                        } else {
                            "CRD present, waiting for Established=True".into()
                        }
                    } else if target.group_kind() == kinds::SECRET
                        && !target.expected_keys.is_empty()
                    {
                        // Once the Secret exists, any missing declared key in `data`
                        // is treated as an immediate mismatch rather than a transient
                        // state because external secret controllers populate keys
                        // atomically when creating the Secret.
                        let missing = check_secret_keys(&obj.data, &target.expected_keys);
                        if missing.is_empty() {
                            return Ok(ReadinessResult::Ready);
                        } else {
                            let ns = target.namespace.as_deref().unwrap_or("?");
                            let message = format!(
                                "Secret {}/{} is missing expected key(s): [{}]",
                                ns,
                                target.name,
                                missing.join(", ")
                            );
                            return Ok(ReadinessResult::ImportMismatch {
                                missing_keys: missing,
                                message,
                            });
                        }
                    } else if target.group_kind() == kinds::SERVICE {
                        // Wait for at least one ready endpoint because a controller
                        // may create the Service before its backing pods are ready.
                        // ExternalName Services have no endpoints and are not
                        // supported as Service imports.
                        let ns = target.namespace.as_deref().unwrap_or("default");
                        match check_service_has_ready_endpoints(client, ns, &target.name).await {
                            Ok(true) => return Ok(ReadinessResult::Ready),
                            Ok(false) => "Service exists, waiting for ready endpoints".into(),
                            Err(e) => {
                                tracing::debug!(
                                    service = %target.name,
                                    error = %e,
                                    "transient error checking endpoints, retrying"
                                );
                                format!("Service exists, endpoints check error: {e}")
                            }
                        }
                    } else if is_immediate_kind(target.group_kind(), has_declared_readiness(&obj))
                        || check_readiness(&obj, target.group_kind())
                    {
                        return Ok(ReadinessResult::Ready);
                    } else {
                        readiness_message(&obj, target.group_kind())
                    }
                }
                Ok(None) => "not found yet".into(),
                Err(e) if classify(&e) == FailureClass::NotFound => "not found yet".into(),
                Err(e) => {
                    // Keep polling through transient API or network failures until
                    // the timeout elapses.
                    tracing::debug!(
                        target.kind = %target.kind,
                        target.name = %target.name,
                        error = %e,
                        "transient error polling import target, retrying"
                    );
                    format!("transient error: {e}")
                }
            },
        };

        on_status(&status_msg);

        let elapsed = start.elapsed();
        if elapsed >= timeout {
            let message = timeout_message(target, &status_msg);
            return Ok(ReadinessResult::TimedOut { elapsed, message });
        }
        tokio::time::sleep(POLL_INTERVAL).await;
    }
}

/// Return the message for an import target that was not ready when the
/// timeout expired. It ends with the last status the poll saw, because a
/// target that exists and is not ready needs a different fix from one that
/// is missing.
fn timeout_message(target: &ImportTarget, last_status: &str) -> String {
    format!(
        "imported {}/{} (apiVersion {}) was not ready before the timeout. Last status: {last_status}.",
        target.kind, target.name, target.api_version
    )
}

/// Check whether a Service has at least one ready endpoint in its
/// EndpointSlices.
///
/// Every way to give a Service endpoints ends in EndpointSlices: Kubernetes
/// writes them for a Service with a selector and mirrors a manual `Endpoints`
/// object into them, and an operator that picks the pods itself writes them
/// directly. In that last case no `Endpoints` object exists.
async fn check_service_has_ready_endpoints(
    client: &Client,
    namespace: &str,
    service_name: &str,
) -> Result<bool, kube::Error> {
    let ar = ApiResource {
        group: "discovery.k8s.io".into(),
        version: "v1".into(),
        api_version: "discovery.k8s.io/v1".into(),
        kind: "EndpointSlice".into(),
        plural: "endpointslices".into(),
    };
    let api: Api<DynamicObject> = Api::namespaced_with(client.clone(), namespace, &ar);
    let of_service =
        ListParams::default().labels(&format!("kubernetes.io/service-name={service_name}"));
    let slices = api.list(&of_service).await?;
    Ok(slices
        .items
        .iter()
        .any(|s| slice_has_ready_endpoint(&s.data)))
}

/// Return whether an EndpointSlice lists an endpoint that takes traffic. The
/// API defines an absent `ready` condition as ready.
fn slice_has_ready_endpoint(slice: &Value) -> bool {
    slice
        .pointer("/endpoints")
        .and_then(Value::as_array)
        .is_some_and(|endpoints| {
            endpoints
                .iter()
                .any(|e| e.pointer("/conditions/ready").and_then(Value::as_bool) != Some(false))
        })
}

/// Return the subset of `expected` keys not present in the live Secret's `data`
/// field. Checks key presence only; values may be empty strings.
pub(super) fn check_secret_keys(secret: &Value, expected: &[String]) -> Vec<String> {
    let Some(data) = secret.pointer("/data").and_then(Value::as_object) else {
        return expected.to_vec();
    };
    expected
        .iter()
        .filter(|k| !data.contains_key(k.as_str()))
        .cloned()
        .collect()
}

/// Split an `apiVersion` string into `(group, version)`, such as `"v1"` into
/// `("", "v1")` and `"apps/v1"` into `("apps", "v1")`.
pub(super) fn split_api_version(api_version: &str) -> (&str, &str) {
    match api_version.split_once('/') {
        Some((g, v)) => (g, v),
        None => ("", api_version),
    }
}

/// Return the API for `target`'s kind, or `None` while API discovery does
/// not serve that kind, such as before an operator has installed its CRD.
/// Discovery also gives the kind's scope, because a namespaced marker may
/// import a cluster-scoped resource such as a StorageClass or ClusterIssuer.
async fn import_api(
    client: &Client,
    target: &ImportTarget,
) -> Result<Option<Api<DynamicObject>>, ReadinessError> {
    let (group, version) = split_api_version(&target.api_version);
    let gvk = kube::core::GroupVersionKind::gvk(group, version, &target.kind);
    let (ar, caps) = match kube::discovery::oneshot::pinned_kind(client, &gvk).await {
        Ok(found) => found,
        Err(e) => {
            tracing::debug!(
                api_version = %target.api_version,
                kind = %target.kind,
                error = %e,
                "imported kind not served yet, retrying"
            );
            return Ok(None);
        }
    };
    let api = match caps.scope {
        Scope::Namespaced => {
            // Reject namespaced targets without a namespace rather than
            // defaulting to "default".
            let ns = target.namespace.as_deref().ok_or_else(|| {
                ReadinessError::MalformedImportTarget(format!(
                    "namespaced import target {}/{} has no namespace (marker malformed); build the cluster again and deploy.",
                    target.kind, target.name
                ))
            })?;
            Api::namespaced_with(client.clone(), ns, &ar)
        }
        Scope::Cluster => Api::all_with(client.clone(), &ar),
    };
    Ok(Some(api))
}

/// An external resource that a manifest expects another controller to create.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Expectation {
    pub api_version: String,
    pub kind: String,
    pub name: String,
}

impl Expectation {
    pub fn display(&self) -> String {
        format!("{}/{}", self.kind, self.name)
    }
}

/// Parse the `kix.run/expects` annotation of a manifest, ignoring malformed
/// entries.
pub(crate) fn expectations(manifest: &Value) -> Vec<Expectation> {
    manifest
        .pointer("/metadata/annotations")
        .and_then(|a| a.get(keys::EXPECTS))
        .and_then(Value::as_str)
        .map(|s| {
            s.split(',')
                .filter_map(|entry| {
                    let mut parts = entry.trim().splitn(3, '|');
                    let api_version = parts.next()?.to_string();
                    let kind = parts.next()?.to_string();
                    let name = parts.next()?.to_string();
                    if api_version.is_empty() || kind.is_empty() || name.is_empty() {
                        return None;
                    }
                    Some(Expectation {
                        api_version,
                        kind,
                        name,
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

/// Wait until every object the manifest expects exists, in the manifest's
/// namespace (or at cluster scope for a cluster-scoped kind). Returns the
/// first expectation still unmet at the timeout, with the reason.
pub(crate) async fn wait_for_expectations(
    client: &Client,
    manifest: &Value,
    timeout: Duration,
    cancel: &CancelToken,
) -> Result<(), (Expectation, String)> {
    let expected = expectations(manifest);
    if expected.is_empty() {
        return Ok(());
    }
    let namespace = manifest
        .pointer("/metadata/namespace")
        .and_then(Value::as_str)
        .map(str::to_string);
    let start = Instant::now();
    for e in expected {
        let (group, version) = split_api_version(&e.api_version);
        let gvk = kube::core::GroupVersionKind::gvk(group, version, &e.kind);
        let (ar, caps) = kube::discovery::oneshot::pinned_kind(client, &gvk)
            .await
            .map_err(|err| (e.clone(), format!("the kind is not served: {err}")))?;
        let api: Api<DynamicObject> = match caps.scope {
            Scope::Cluster => Api::all_with(client.clone(), &ar),
            Scope::Namespaced => {
                let ns = namespace.as_deref().ok_or_else(|| {
                    (
                        e.clone(),
                        "the referring manifest has no namespace".to_string(),
                    )
                })?;
                Api::namespaced_with(client.clone(), ns, &ar)
            }
        };
        loop {
            if cancel.is_cancelled() {
                return Err((e, "cancelled".to_string()));
            }
            match api.get_opt(&e.name).await {
                Ok(Some(_)) => break,
                Ok(None) => {}
                Err(err) => return Err((e, format!("lookup failed: {err}"))),
            }
            if start.elapsed() >= timeout {
                return Err((e, format!("not found after {}s", timeout.as_secs())));
            }
            tokio::time::sleep(Duration::from_secs(2)).await;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A Service that exists but has no ready endpoints times out with
    /// that status, so the message does not say the Service is missing.
    #[test]
    fn a_timeout_names_the_last_status() {
        let target = ImportTarget {
            kind: "Service".into(),
            api_version: "v1".into(),
            name: "rabbitmq".into(),
            namespace: Some("queue".into()),
            expected_keys: Vec::new(),
            served_versions: Vec::new(),
            existence_only: false,
        };
        let message = timeout_message(&target, "Service exists, waiting for ready endpoints");
        assert_eq!(
            message,
            "imported Service/rabbitmq (apiVersion v1) was not ready before the timeout. Last status: Service exists, waiting for ready endpoints."
        );
        assert!(!message.contains("not found"));
    }

    /// The slices of a Service without a selector, which an operator writes,
    /// count like those that Kubernetes writes.
    #[test]
    fn a_slice_is_ready_with_one_ready_endpoint() {
        let slice = |endpoints: Value| serde_json::json!({ "endpoints": endpoints });
        let pod = |ready: Value| serde_json::json!({ "addresses": ["10.0.0.1"], "conditions": { "ready": ready } });
        assert!(slice_has_ready_endpoint(&slice(serde_json::json!([
            pod(false.into()),
            pod(true.into())
        ]))));
        assert!(slice_has_ready_endpoint(&slice(serde_json::json!([{
            "addresses": ["10.0.0.1"]
        }]))));
        assert!(!slice_has_ready_endpoint(&slice(serde_json::json!([pod(
            false.into()
        )]))));
        assert!(!slice_has_ready_endpoint(&slice(serde_json::json!([]))));
        assert!(!slice_has_ready_endpoint(&slice(Value::Null)));
    }
}
