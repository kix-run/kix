//! API discovery for served resource types and dynamic object clients.
//!
//! Discovery reads the aggregated discovery document
//! (`apidiscovery.k8s.io/v2`) from `/api` and `/apis`, which lists every
//! group, version, and kind in two answers. Every Kubernetes Kix supports
//! serves it ([`super::kubernetes_version::MINIMUM`]). A server that answers
//! with the older plain document is refused
//! ([`super::kubernetes_version::Unsupported::NoAggregatedDiscovery`]).

use std::collections::HashSet;
use std::ops::Deref;

use kube::core::discovery::v2::{
    ACCEPT_AGGREGATED_DISCOVERY_V2, APIGroupDiscovery, APIGroupDiscoveryList,
};

use super::errors::FetchError;
use super::kubernetes_version::Unsupported;
use crate::manifest::types::{CLUSTER_SCOPED, ResourceId};
use kube::{
    api::{Api, DynamicObject},
    client::Client,
    discovery::{ApiResource, Scope},
};

/// The freshness the aggregated discovery document gives a group version
/// whose API server did not answer, such as an add-on API that is down.
const STALE: &str = "Stale";

/// The kind of the aggregated discovery document.
const AGGREGATED_KIND: &str = "APIGroupDiscoveryList";

/// The listable resources a cluster serves, with their scope, and the group
/// versions whose API did not answer.
///
/// It derefs to the resources, core group first, then the groups in the
/// order the API server lists them. Look an API up with [`find`], by group
/// and kind.
#[derive(Debug, Clone, Default)]
pub struct Discovery {
    resources: Vec<(ApiResource, Scope)>,
    unavailable: Vec<Unavailable>,
    /// The resources are only some of the kinds the cluster serves, as with
    /// saved objects ([`Discovery::partial`]).
    partial: bool,
}

/// A group version the API server lists but could not serve, such as the
/// group of an aggregated APIService whose backing Service is down. Kix does
/// not know which kinds it serves.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Unavailable {
    pub group: String,
    pub version: String,
    /// What the API server answered.
    pub reason: String,
}

impl std::fmt::Display for Unavailable {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}/{}", self.group, self.version)
    }
}

impl Deref for Discovery {
    type Target = [(ApiResource, Scope)];

    fn deref(&self) -> &Self::Target {
        &self.resources
    }
}

impl From<Vec<(ApiResource, Scope)>> for Discovery {
    /// Hold `resources` as a discovery in which every group answered.
    fn from(resources: Vec<(ApiResource, Scope)>) -> Discovery {
        Discovery {
            resources,
            unavailable: Vec::new(),
            partial: false,
        }
    }
}

impl Discovery {
    /// Return this discovery marked as listing only some of the kinds the
    /// cluster serves, as discovery of saved objects does
    /// ([`super::saved`]). A reader then counts an object of a kind it
    /// lacks as not read, rather than as missing.
    pub fn partial(self) -> Discovery {
        Discovery {
            partial: true,
            ..self
        }
    }

    /// Return whether [`Discovery::partial`] marked this discovery.
    pub fn is_partial(&self) -> bool {
        self.partial
    }

    /// Return the group versions whose API did not answer, sorted.
    pub fn unavailable(&self) -> &[Unavailable] {
        &self.unavailable
    }

    /// Return the first unavailable version of `group`, when one of its
    /// versions did not answer. A kind of `group` that this discovery lacks
    /// may be served behind it.
    pub fn unavailable_in(&self, group: &str) -> Option<&Unavailable> {
        self.unavailable.iter().find(|u| u.group == group)
    }

    /// Refuse when the kind of any of `ids` is missing here and a version of
    /// its group did not answer, because Kix cannot tell whether such an
    /// object exists.
    pub fn require_kinds_of<'a>(
        &self,
        ids: impl IntoIterator<Item = &'a ResourceId>,
    ) -> Result<(), FetchError> {
        let mut unavailable: Vec<Unavailable> = Vec::new();
        for rid in ids {
            if find(self, &rid.group, &rid.kind).is_some() {
                continue;
            }
            for u in self.unavailable.iter().filter(|u| u.group == rid.group) {
                if !unavailable.contains(u) {
                    unavailable.push(u.clone());
                }
            }
        }
        if unavailable.is_empty() {
            return Ok(());
        }
        unavailable.sort_by(|a, b| (&a.group, &a.version).cmp(&(&b.group, &b.version)));
        Err(FetchError::ApiUnavailable { unavailable })
    }

    pub fn into_resources(self) -> Vec<(ApiResource, Scope)> {
        self.resources
    }
}

/// Run API discovery and return all listable resources with their scope.
/// Refuse when the API of any group version does not answer
/// ([`FetchError::ApiUnavailable`]), for a command that must see every
/// object.
pub async fn discover_resources(client: &Client) -> Result<Discovery, FetchError> {
    let found = read(client, None).await?;
    if !found.unavailable.is_empty() {
        return Err(FetchError::ApiUnavailable {
            unavailable: found.unavailable,
        });
    }
    tracing::debug!(count = found.resources.len(), "API resources discovered");
    Ok(found)
}

/// Run API discovery as [`discover_resources`] does, but keep going when the
/// API of a group version does not answer. The result names those group
/// versions ([`Discovery::unavailable`]), and the caller decides what it
/// cannot do without them. Refuse when it is one of Kix's own groups
/// ([`require_kix_groups`]).
pub async fn discover_available(client: &Client) -> Result<Discovery, FetchError> {
    require_kix_groups(read(client, None).await?)
}

/// Discover listable resources in the named API groups only (`""` for the
/// core group), reading `/api` only when the core group is named and `/apis`
/// only when another group is. Groups the cluster does not list are omitted,
/// and a group version whose API does not answer is named in
/// [`Discovery::unavailable`]. Refuse as [`discover_available`] does.
pub async fn discover_groups(client: &Client, groups: &[&str]) -> Result<Discovery, FetchError> {
    require_kix_groups(read(client, Some(groups)).await?)
}

/// Discover Kix's own API group and the retired ones only, for a caller that
/// reads nothing but Kix's records. An unavailable add-on API cannot stop it.
/// Refuse as [`discover_available`] does.
pub async fn discover_kix_groups(client: &Client) -> Result<Discovery, FetchError> {
    let groups: Vec<&str> = std::iter::once(crate::manifest::keys::GROUP)
        .chain(crate::legacy_domain::DOMAINS.iter().copied())
        .collect();
    discover_groups(client, &groups).await
}

/// Refuse when a version of Kix's own group, or of a retired one, did not
/// answer. Without it a caller would read the deployment records as not
/// installed, rather than as unread.
fn require_kix_groups(discovery: Discovery) -> Result<Discovery, FetchError> {
    let kix: Vec<Unavailable> = discovery
        .unavailable
        .iter()
        .filter(|u| {
            u.group == crate::manifest::keys::GROUP
                || crate::legacy_domain::DOMAINS.contains(&u.group.as_str())
        })
        .cloned()
        .collect();
    if kix.is_empty() {
        Ok(discovery)
    } else {
        Err(FetchError::ApiUnavailable { unavailable: kix })
    }
}

/// Read `/api` and `/apis` at once, or only what `only` needs, and keep the
/// groups `only` names (every group when `None`).
async fn read(client: &Client, only: Option<&[&str]>) -> Result<Discovery, FetchError> {
    let wanted = |name: &str| only.is_none_or(|only| only.contains(&name));
    let core = async {
        if wanted("") {
            document(client, "/api").await.map(Some)
        } else {
            Ok(None)
        }
    };
    let apis = async {
        if only.is_none_or(|only| only.iter().any(|g| !g.is_empty())) {
            document(client, "/apis").await.map(Some)
        } else {
            Ok(None)
        }
    };
    let (core, apis) = futures::try_join!(core, apis)?;
    let mut found = Discovery::default();
    for group in core.into_iter().flat_map(|list| list.items) {
        add_group(&mut found, "", group);
    }
    for group in apis.into_iter().flat_map(|list| list.items) {
        let name = group
            .metadata
            .as_ref()
            .and_then(|m| m.name.clone())
            .unwrap_or_default();
        if !name.is_empty() && wanted(&name) {
            add_group(&mut found, &name, group);
        }
    }
    found
        .unavailable
        .sort_by(|a, b| (&a.group, &a.version).cmp(&(&b.group, &b.version)));
    Ok(found)
}

/// Add the listable kinds of group `name` to `found`. The document lists the
/// versions in order of preference, and within a group the first version
/// that serves a kind wins, because a group may serve some kinds only at an
/// older version (operator.victoriametrics.com serves kinds at both v1 and
/// v1beta1). A `Stale` version is unavailable and adds no kinds.
fn add_group(found: &mut Discovery, name: &str, group: APIGroupDiscovery) {
    let mut seen_kinds = HashSet::new();
    for v in group.versions {
        let Some(version) = v.version else { continue };
        if v.freshness.as_deref() == Some(STALE) {
            found.unavailable.push(Unavailable {
                group: name.to_string(),
                version,
                reason: "marked Stale by the API server".into(),
            });
            continue;
        }
        let gv = kube::core::GroupVersion::gv(name, &version);
        for r in v.resources {
            let (Some(kind), Some(plural)) = (r.response_kind.and_then(|k| k.kind), r.resource)
            else {
                continue;
            };
            if kind.is_empty() || !r.verbs.iter().any(|v| v == "list") {
                continue;
            }
            if !seen_kinds.insert(kind.clone()) {
                continue;
            }
            let scope = match r.scope.as_deref() {
                Some("Namespaced") => Scope::Namespaced,
                _ => Scope::Cluster,
            };
            let ar = ApiResource {
                group: name.to_string(),
                version: version.clone(),
                api_version: gv.api_version(),
                kind,
                plural,
            };
            found.resources.push((ar, scope));
        }
    }
}

/// Read the aggregated discovery document at `path`. Refuse a server that
/// answers with the plain document.
async fn document(client: &Client, path: &str) -> Result<APIGroupDiscoveryList, FetchError> {
    let request = http::Request::get(path)
        .header(http::header::ACCEPT, ACCEPT_AGGREGATED_DISCOVERY_V2)
        .body(Vec::new())
        .map_err(|e| FetchError::DiscoveryError(kube::Error::HttpError(e)))?;
    let doc: serde_json::Value = client
        .request(request)
        .await
        .map_err(FetchError::DiscoveryError)?;
    let kind = doc
        .get("kind")
        .and_then(serde_json::Value::as_str)
        .unwrap_or_default();
    if kind != AGGREGATED_KIND {
        return Err(Unsupported::NoAggregatedDiscovery {
            path: path.to_string(),
            kind: kind.to_string(),
        }
        .into());
    }
    decode(doc).map_err(|e| FetchError::DiscoveryError(kube::Error::SerdeError(e)))
}

/// Decode an aggregated discovery document, reading a `null` field as one
/// the server left out. Go writes an empty list as `null`, and some
/// aggregated APIs serve it, such as KubeVirt's `subresources.kubevirt.io`
/// with `"verbs": null`. The document's list fields default to empty only
/// when they are missing.
fn decode(mut doc: serde_json::Value) -> Result<APIGroupDiscoveryList, serde_json::Error> {
    drop_nulls(&mut doc);
    serde_json::from_value(doc)
}

/// Remove every object field whose value is `null`, at any depth.
fn drop_nulls(value: &mut serde_json::Value) {
    match value {
        serde_json::Value::Object(map) => {
            map.retain(|_, v| !v.is_null());
            map.values_mut().for_each(drop_nulls);
        }
        serde_json::Value::Array(items) => items.iter_mut().for_each(drop_nulls),
        _ => {}
    }
}

/// Join the group versions of `unavailable` for a message:
/// `a/v1`, `a/v1 and b/v1`, or `a/v1, b/v1, and c/v1`.
pub(crate) fn and_list(unavailable: &[Unavailable]) -> String {
    let names: Vec<String> = unavailable.iter().map(|u| format!("`{u}`")).collect();
    match names.as_slice() {
        [] => String::new(),
        [one] => one.clone(),
        [a, b] => format!("{a} and {b}"),
        [rest @ .., last] => format!("{}, and {last}", rest.join(", ")),
    }
}

/// Merge a fresh discovery into an existing cache by `(group, kind)`.
///
/// Kubernetes rebuilds its aggregated discovery document after CRD writes and
/// can transiently omit unrelated groups, so a refresh preserves kinds the
/// cluster previously served.
///
/// When every listed group version answered, fresh entries replace cached
/// ones so kinds track preferred-version changes. When a group version did
/// not answer, cached entries take precedence and the fresh discovery only
/// adds missing `(group, kind)` keys, so an unavailable version does not
/// move a kind to an older one.
pub(crate) fn merge_discovery(
    existing: &[(ApiResource, Scope)],
    fresh: Discovery,
) -> Vec<(ApiResource, Scope)> {
    let key = |ar: &ApiResource| (ar.group.clone(), ar.kind.clone());
    let (mut merged, rest) = if fresh.unavailable.is_empty() {
        (fresh.resources, existing.to_vec())
    } else {
        (existing.to_vec(), fresh.resources)
    };
    let known: HashSet<(String, String)> = merged.iter().map(|(ar, _)| key(ar)).collect();
    merged.extend(rest.into_iter().filter(|(ar, _)| !known.contains(&key(ar))));
    merged
}

/// Return the discovered API that serves `kind` in API group `group` (`""`
/// for the core group). Two groups can serve one kind, such as `Job` in
/// `batch` and in `batch.volcano.sh`, so every lookup of an API by kind goes
/// through this function with the object's group.
pub fn find<'a>(
    discovery: &'a [(ApiResource, Scope)],
    group: &str,
    kind: &str,
) -> Option<&'a (ApiResource, Scope)> {
    discovery
        .iter()
        .find(|(ar, _)| ar.group == group && ar.kind == kind)
}

/// What [`lookup_kind`] found for a group and kind.
#[derive(Debug, Clone)]
pub(crate) enum KindLookup {
    Served(ApiResource, Scope),
    /// The cluster does not serve the kind, so no object of it exists.
    /// Kubernetes deletes a custom resource's objects with its
    /// CustomResourceDefinition, and an object cannot be created before
    /// its kind is served.
    NotServed,
}

/// Return the API that serves `kind` in `group`, from `cached` when it has
/// it, or else from a fresh discovery of the group. Return
/// [`KindLookup::NotServed`] only when the cluster lists no such group, or
/// every version of the group answered and none serves the kind. A group
/// version whose API does not answer is an error
/// ([`FetchError::ApiUnavailable`]), because objects of the kind may still
/// exist behind it.
pub(crate) async fn lookup_kind(
    client: &Client,
    cached: &[(ApiResource, Scope)],
    group: &str,
    kind: &str,
) -> Result<KindLookup, FetchError> {
    if let Some((ar, scope)) = find(cached, group, kind) {
        return Ok(KindLookup::Served(ar.clone(), scope.clone()));
    }
    let fresh = discover_groups(client, &[group]).await?;
    if let Some((ar, scope)) = find(&fresh, group, kind) {
        return Ok(KindLookup::Served(ar.clone(), scope.clone()));
    }
    if fresh.unavailable_in(group).is_some() {
        return Err(FetchError::ApiUnavailable {
            unavailable: fresh
                .unavailable
                .into_iter()
                .filter(|u| u.group == group)
                .collect(),
        });
    }
    Ok(KindLookup::NotServed)
}

/// Build a dynamic [`Api`] handle for `rid`. Namespaced kinds keyed with
/// [`CLUSTER_SCOPED`] target the `default` namespace so pruning can read and
/// delete legacy objects that omitted a namespace.
pub(crate) fn api_for(
    client: &Client,
    ar: &ApiResource,
    scope: &Scope,
    rid: &ResourceId,
) -> Api<DynamicObject> {
    match scope {
        Scope::Namespaced => {
            let ns = if rid.namespace == CLUSTER_SCOPED {
                "default"
            } else {
                rid.namespace.as_str()
            };
            Api::namespaced_with(client.clone(), ns, ar)
        }
        Scope::Cluster => Api::all_with(client.clone(), ar),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cluster::fake_api::{FakeApi, TWO_VERSION_GROUP};

    const RBAC_V1: &str = "/apis/rbac.authorization.k8s.io/v1";
    const TWO_V1: &str = "/apis/example.kix.test/v1";

    /// Two groups that serve one kind are told apart by the group, whichever
    /// the cluster lists first.
    #[test]
    fn find_matches_the_group_as_well_as_the_kind() {
        let job = |group: &str, version: &str| {
            let gvk = kube::api::GroupVersionKind::gvk(group, version, "Job");
            (ApiResource::from_gvk(&gvk), Scope::Namespaced)
        };
        let discovery = vec![job("batch.volcano.sh", "v1alpha1"), job("batch", "v1")];
        let found = |group| find(&discovery, group, "Job").map(|(ar, _)| ar.group.as_str());
        assert_eq!(found("batch"), Some("batch"));
        assert_eq!(found("batch.volcano.sh"), Some("batch.volcano.sh"));
        assert_eq!(found(""), None);
    }

    /// Return `(kind, version)` pairs for resources in `TWO_VERSION_GROUP`, sorted.
    fn versions_of(resources: &[(ApiResource, Scope)]) -> Vec<(String, String)> {
        let mut v: Vec<(String, String)> = resources
            .iter()
            .filter(|(ar, _)| ar.group == TWO_VERSION_GROUP)
            .map(|(ar, _)| (ar.kind.clone(), ar.version.clone()))
            .collect();
        v.sort();
        v
    }

    fn pair(kind: &str, version: &str) -> (String, String) {
        (kind.to_string(), version.to_string())
    }

    /// One discovery is two requests, `/api` and `/apis`, and finds the
    /// kinds of the core group and of the other groups.
    #[tokio::test]
    async fn discovery_reads_two_documents() {
        let api = FakeApi::new([]);
        let found = discover_resources(&api.client()).await.unwrap();
        for (group, kind) in [
            ("", "ConfigMap"),
            ("rbac.authorization.k8s.io", "ClusterRole"),
            ("apps", "Deployment"),
        ] {
            assert!(find(&found, group, kind).is_some(), "{group} {kind}");
        }
        let mut requests = api.requests();
        requests.sort();
        assert_eq!(requests, ["GET /api", "GET /apis"]);
    }

    /// A server that answers with the plain discovery document, as one
    /// older than Kubernetes 1.30 can, is refused and named.
    #[tokio::test]
    async fn a_server_without_aggregated_discovery_is_refused() {
        let api = FakeApi::new([]);
        api.legacy_discovery();
        for err in [
            discover_resources(&api.client()).await.unwrap_err(),
            discover_available(&api.client()).await.unwrap_err(),
            discover_groups(&api.client(), &["apps"]).await.unwrap_err(),
        ] {
            assert!(
                matches!(
                    err,
                    FetchError::Unsupported(Unsupported::NoAggregatedDiscovery { .. })
                ),
                "{err}"
            );
            assert!(err.to_string().starts_with("[K7858]"), "{err}");
        }
    }

    /// A group's preferred version comes first, and the first version that
    /// serves a kind wins: `Gizmo` at v1, `Gadget` from v1beta1.
    #[tokio::test]
    async fn the_preferred_version_of_a_kind_wins() {
        let api = FakeApi::new([]);
        let found = discover_resources(&api.client()).await.unwrap();
        assert_eq!(
            versions_of(&found),
            vec![pair("Gadget", "v1beta1"), pair("Gizmo", "v1")]
        );
    }

    /// A group version the document leaves out, as it does for a moment
    /// after a CRD is Established, adds no kinds, and the other versions of
    /// its group still do.
    #[tokio::test]
    async fn a_version_left_out_of_the_document_adds_no_kinds() {
        let api = FakeApi::new([]);
        api.fail_next(TWO_V1, 1, 404);
        let found = discover_resources(&api.client()).await.unwrap();
        assert_eq!(
            versions_of(&found),
            vec![pair("Gadget", "v1beta1"), pair("Gizmo", "v1beta1")]
        );
        assert!(found.unavailable().is_empty());
    }

    /// A `null` list in the document reads as an empty one. KubeVirt's
    /// aggregated API serves `"verbs": null` for resources nobody lists.
    #[test]
    fn a_null_list_reads_as_empty() {
        let doc = serde_json::json!({
            "kind": "APIGroupDiscoveryList",
            "apiVersion": "apidiscovery.k8s.io/v2",
            "metadata": {},
            "items": [{
                "metadata": { "name": "subresources.kubevirt.io" },
                "versions": [{
                    "version": "v1",
                    "freshness": "Current",
                    "resources": [{
                        "resource": "virtualmachines",
                        "responseKind": { "group": "", "version": "", "kind": "VirtualMachine" },
                        "scope": "Namespaced",
                        "verbs": null,
                        "subresources": [{ "subresource": "start", "verbs": null }],
                    }],
                }],
            }, {
                "metadata": { "name": "apps" },
                "versions": [{
                    "version": "v1",
                    "freshness": "Current",
                    "resources": [{
                        "resource": "deployments",
                        "responseKind": { "group": "", "version": "", "kind": "Deployment" },
                        "scope": "Namespaced",
                        "verbs": ["get", "list"],
                        "shortNames": null,
                    }],
                }],
            }],
        });
        let mut found = Discovery::default();
        for group in decode(doc).unwrap().items {
            let name = group.metadata.as_ref().and_then(|m| m.name.clone());
            add_group(&mut found, &name.unwrap_or_default(), group);
        }
        let kinds: Vec<&str> = found.iter().map(|(ar, _)| ar.kind.as_str()).collect();
        assert_eq!(kinds, ["Deployment"]);
    }

    /// A group version whose API does not answer (`Stale`) is named. The
    /// lenient discovery keeps every other kind, and the strict one refuses.
    #[tokio::test]
    async fn an_unavailable_group_version_is_named() {
        let api = FakeApi::new([]);
        api.fail_next(RBAC_V1, u32::MAX, 503);

        let found = discover_available(&api.client()).await.unwrap();
        assert!(find(&found, "", "ConfigMap").is_some());
        assert!(find(&found, "rbac.authorization.k8s.io", "ClusterRole").is_none());
        let names: Vec<String> = found
            .unavailable()
            .iter()
            .map(ToString::to_string)
            .collect();
        assert_eq!(names, vec!["rbac.authorization.k8s.io/v1"]);

        let err = discover_resources(&api.client()).await.unwrap_err();
        assert!(
            matches!(&err, FetchError::ApiUnavailable { unavailable } if unavailable.len() == 1),
            "{err}"
        );
        assert!(
            err.to_string().contains("`rbac.authorization.k8s.io/v1`"),
            "{err}"
        );
    }

    /// Kix's own group is never optional, so lenient discovery refuses when
    /// it does not answer.
    #[tokio::test]
    async fn an_unavailable_kix_group_is_refused() {
        let api = FakeApi::new([]);
        let path = format!("/apis/{}/v1alpha1", crate::manifest::keys::GROUP);
        api.fail_next(&path, u32::MAX, 503);
        let err = discover_available(&api.client()).await.unwrap_err();
        assert!(
            err.to_string().contains(crate::manifest::keys::GROUP),
            "{err}"
        );
        assert!(
            discover_groups(&api.client(), &[crate::manifest::keys::GROUP])
                .await
                .is_err()
        );
    }

    /// A reader of Kix's records discovers only Kix's groups, so an add-on
    /// API that is down does not stop it, and Kix's own group is found.
    #[tokio::test]
    async fn kix_group_discovery_ignores_an_unavailable_add_on_api() {
        let api = FakeApi::new([]);
        api.fail_next(RBAC_V1, u32::MAX, 503);
        let found = discover_kix_groups(&api.client()).await.unwrap();
        assert!(found.unavailable().is_empty());
        assert!(!found.is_empty());
        assert!(
            found
                .iter()
                .all(|(ar, _)| ar.group == crate::manifest::keys::GROUP)
        );
        assert_eq!(api.requests(), ["GET /apis"]);
    }

    /// Discovery of named groups reads only the document that lists them.
    #[tokio::test]
    async fn group_discovery_reads_only_the_document_it_needs() {
        let api = FakeApi::new([]);
        let apps = discover_groups(&api.client(), &["apps"]).await.unwrap();
        assert!(find(&apps, "apps", "Deployment").is_some());
        assert!(find(&apps, "", "ConfigMap").is_none());
        assert!(find(&apps, "batch", "Job").is_none());
        assert_eq!(api.requests(), ["GET /apis"]);

        let api = FakeApi::new([]);
        let core = discover_groups(&api.client(), &[""]).await.unwrap();
        assert!(find(&core, "", "ConfigMap").is_some());
        assert_eq!(api.requests(), ["GET /api"]);
    }

    /// An unavailable group stops only a caller that needs a kind of it.
    #[test]
    fn require_kinds_of_refuses_only_the_unavailable_group() {
        let cm = kube::api::GroupVersionKind::gvk("", "v1", "ConfigMap");
        let discovery = Discovery {
            resources: vec![(ApiResource::from_gvk(&cm), Scope::Namespaced)],
            unavailable: vec![Unavailable {
                group: "metrics.k8s.io".into(),
                version: "v1beta1".into(),
                reason: "HTTP 503".into(),
            }],
            partial: false,
        };
        let rid = |group: &str, kind: &str| ResourceId {
            group: group.into(),
            kind: kind.into(),
            namespace: "default".into(),
            name: "x".into(),
        };
        let config_map = rid("", "ConfigMap");
        let unknown = rid("example.com", "Widget");
        let metrics = rid("metrics.k8s.io", "PodMetrics");
        assert!(discovery.require_kinds_of([&config_map, &unknown]).is_ok());
        let err = discovery
            .require_kinds_of([&config_map, &metrics])
            .unwrap_err();
        assert!(
            err.to_string().contains("`metrics.k8s.io/v1beta1`"),
            "{err}"
        );
    }

    /// A refresh in which a version did not answer does not move a cached
    /// kind to the older version, but still adds a kind the cache lacks. A
    /// complete refresh replaces the cached entry.
    #[tokio::test]
    async fn a_partial_refresh_does_not_downgrade_a_cached_kind() {
        let api = FakeApi::new([]);
        let complete = discover_groups(&api.client(), &[TWO_VERSION_GROUP])
            .await
            .unwrap();
        let cached: Vec<(ApiResource, Scope)> = complete
            .iter()
            .filter(|(ar, _)| ar.kind == "Gizmo")
            .cloned()
            .collect();

        api.fail_next(TWO_V1, 1, 503);
        let partial = discover_groups(&api.client(), &[TWO_VERSION_GROUP])
            .await
            .unwrap();
        let merged = merge_discovery(&cached, partial);
        assert_eq!(
            versions_of(&merged),
            vec![pair("Gadget", "v1beta1"), pair("Gizmo", "v1")]
        );

        let stale: Vec<(ApiResource, Scope)> = merged
            .into_iter()
            .map(|(mut ar, scope)| {
                ar.version = "v1alpha1".into();
                (ar, scope)
            })
            .collect();
        let merged = merge_discovery(&stale, complete);
        assert_eq!(
            versions_of(&merged),
            vec![pair("Gadget", "v1beta1"), pair("Gizmo", "v1")]
        );
    }
}
