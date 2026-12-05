//! API discovery for served resource types and dynamic object clients.
//!
//! One discovery round asks `/api` and `/apis` for the aggregated discovery
//! document (`apidiscovery.k8s.io/v2`), which lists every group, version,
//! and kind in two answers. A server that does not offer it answers with the
//! plain group list instead, and the round then reads each group version,
//! several at once. Both forms give the same [`Discovery`].

use std::collections::{HashMap, HashSet};
use std::ops::Deref;
use std::time::Duration;

use futures::StreamExt;
use k8s_openapi::apimachinery::pkg::apis::meta::v1::{APIGroupList, APIVersions};
use kube::core::discovery::v2::{
    ACCEPT_AGGREGATED_DISCOVERY_V2, APIGroupDiscovery, APIGroupDiscoveryList,
};

use super::errors::FetchError;
use crate::manifest::types::{CLUSTER_SCOPED, ResourceId};
use kube::{
    api::{Api, DynamicObject},
    client::Client,
    discovery::{ApiResource, Scope},
};

/// Maximum time [`discover_resources`] waits for group versions listed in
/// `/apis` that initially return 404 (for example, immediately after a CRD
/// becomes Established). Only the walk of a server without aggregated
/// discovery can see such a group version.
pub(crate) const DISCOVERY_SETTLE: Duration = Duration::from_secs(30);
const DISCOVERY_BACKOFF_START: Duration = Duration::from_millis(250);
const DISCOVERY_BACKOFF_MAX: Duration = Duration::from_secs(2);

/// The freshness the aggregated discovery document gives a group version
/// whose API server did not answer, such as an add-on API that is down.
const STALE: &str = "Stale";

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
        }
    }
}

impl Discovery {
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
///
/// If a listed group version returns 404, it is read again with backoff
/// until it responds or `DISCOVERY_SETTLE` elapses
/// ([`FetchError::DiscoveryUnsettled`]). Any other error is returned
/// immediately after transport retries.
pub async fn discover_resources(client: &Client) -> Result<Discovery, FetchError> {
    let round = Round::read(client, None).await?;
    if !round.unavailable().is_empty() {
        return Err(FetchError::ApiUnavailable {
            unavailable: round.unavailable(),
        });
    }
    round.settle(client).await
}

/// Run API discovery as [`discover_resources`] does, but keep going when the
/// API of a group version does not answer. The result names those group
/// versions ([`Discovery::unavailable`]), and the caller decides what it
/// cannot do without them. Refuse when it is one of Kix's own groups
/// ([`require_kix_groups`]).
pub async fn discover_available(client: &Client) -> Result<Discovery, FetchError> {
    require_kix_groups(Round::read(client, None).await?.settle(client).await?)
}

/// Discover listable resources in the named API groups only. Groups not listed
/// by the cluster are omitted, and a group version whose API does not answer
/// is named in [`Discovery::unavailable`]. Refuse as [`discover_available`]
/// does.
pub async fn discover_groups(client: &Client, groups: &[&str]) -> Result<Discovery, FetchError> {
    require_kix_groups(
        Round::read(client, Some(groups))
            .await?
            .settle(client)
            .await?,
    )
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

/// Run a single discovery pass without retrying 404 responses. Group versions
/// that return 404 are omitted from `resources` and recorded in `missing`.
pub(crate) async fn discover_resources_once(client: &Client) -> Result<DiscoveryPass, FetchError> {
    let pass = Round::read(client, None).await?.pass();
    if !pass.missing.is_empty() {
        tracing::debug!(missing = ?pass.missing, "group versions answered 404");
    }
    Ok(pass)
}

/// Result of a single discovery pass. `missing` lists group-version paths that
/// returned 404, and `unavailable` the group versions whose API did not
/// answer. Neither adds to `resources`.
#[derive(Debug, Default)]
pub(crate) struct DiscoveryPass {
    pub resources: Vec<(ApiResource, Scope)>,
    pub missing: Vec<String>,
    pub unavailable: Vec<Unavailable>,
}

/// What one group version answered.
#[derive(Debug, Clone)]
enum Answer {
    Served(Vec<(ApiResource, Scope)>),
    /// Listed in `/apis`, but its own document answered 404.
    Missing,
    /// Its API did not answer: a 5xx, or a stale aggregated entry.
    Unavailable(String),
}

/// One group with its versions in walk order: the preferred version first,
/// then newest first by Kubernetes version priority.
#[derive(Debug)]
struct Group {
    name: String,
    versions: Vec<String>,
}

/// One discovery round: the groups in the order the API server lists them,
/// core first, and what each of their versions answered.
#[derive(Debug)]
struct Round {
    groups: Vec<Group>,
    answers: HashMap<(String, String), Answer>,
}

/// What `/api` or `/apis` answered to a request that prefers the aggregated
/// document.
enum Root<Plain> {
    Aggregated(APIGroupDiscoveryList),
    Plain(Plain),
}

impl Round {
    /// Read `only` (or all groups, starting with core, when `None`).
    async fn read(client: &Client, only: Option<&[&str]>) -> Result<Round, FetchError> {
        let core = async {
            match only {
                Some(_) => Ok(None),
                None => root::<APIVersions>(client, "/api", "APIVersions")
                    .await
                    .map(Some),
            }
        };
        let (core, apis) =
            futures::try_join!(core, root::<APIGroupList>(client, "/apis", "APIGroupList"))?;
        let wanted = |name: &str| only.is_none_or(|only| only.contains(&name));
        let mut round = Round {
            groups: Vec::new(),
            answers: HashMap::new(),
        };
        let mut walk: Vec<(String, String)> = Vec::new();
        match core {
            None => {}
            Some(Root::Aggregated(list)) => {
                for g in list.items {
                    round.add_aggregated("", g);
                }
            }
            Some(Root::Plain(core)) => {
                round.add_plain("", Some("v1"), core.versions, &mut walk);
            }
        }
        match apis {
            Root::Aggregated(list) => {
                for g in list.items {
                    let name = g
                        .metadata
                        .as_ref()
                        .and_then(|m| m.name.clone())
                        .unwrap_or_default();
                    if !name.is_empty() && wanted(&name) {
                        round.add_aggregated(&name, g);
                    }
                }
            }
            Root::Plain(list) => {
                for g in list.groups.into_iter().filter(|g| wanted(&g.name)) {
                    let versions = g.versions.into_iter().map(|v| v.version).collect();
                    let preferred = g.preferred_version.map(|v| v.version);
                    round.add_plain(&g.name, preferred.as_deref(), versions, &mut walk);
                }
            }
        }
        round.fetch(client, walk).await?;
        Ok(round)
    }

    /// Add a group from the aggregated document, whose versions come in
    /// order of preference with their kinds.
    fn add_aggregated(&mut self, name: &str, g: APIGroupDiscovery) {
        let mut versions = Vec::new();
        for v in g.versions {
            let Some(version) = v.version else { continue };
            let answer = if v.freshness.as_deref() == Some(STALE) {
                Answer::Unavailable("the API server reports its discovery as stale".into())
            } else {
                let gv = kube::core::GroupVersion::gv(name, &version);
                Answer::Served(
                    v.resources
                        .into_iter()
                        .filter_map(|r| {
                            let kind = r.response_kind?.kind?;
                            let plural = r.resource?;
                            if kind.is_empty() || !r.verbs.iter().any(|v| v == "list") {
                                return None;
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
                            Some((ar, scope))
                        })
                        .collect(),
                )
            };
            self.answers
                .insert((name.to_string(), version.clone()), answer);
            versions.push(version);
        }
        self.groups.push(Group {
            name: name.to_string(),
            versions,
        });
    }

    /// Add a group from the plain group list, and queue each of its
    /// versions in `walk`.
    fn add_plain(
        &mut self,
        name: &str,
        preferred: Option<&str>,
        mut versions: Vec<String>,
        walk: &mut Vec<(String, String)>,
    ) {
        versions.sort_by_cached_key(|v| {
            (
                Some(v.as_str()) != preferred,
                std::cmp::Reverse(kube::core::Version::parse(v).priority()),
            )
        });
        walk.extend(versions.iter().map(|v| (name.to_string(), v.clone())));
        self.groups.push(Group {
            name: name.to_string(),
            versions,
        });
    }

    /// Read the document of each of `walk`, at most
    /// [`super::inventory::sweep_concurrency`] at once, and record what each
    /// answered.
    async fn fetch(
        &mut self,
        client: &Client,
        walk: Vec<(String, String)>,
    ) -> Result<(), FetchError> {
        let answers: Vec<((String, String), Result<Answer, FetchError>)> =
            futures::stream::iter(walk.into_iter().map(|(group, version)| async move {
                let answer = read_group_version(client, &group, &version).await;
                ((group, version), answer)
            }))
            .buffer_unordered(super::inventory::sweep_concurrency())
            .collect()
            .await;
        for (key, answer) in answers {
            self.answers.insert(key, answer?);
        }
        Ok(())
    }

    /// Return the path of each group version that answered 404, in walk
    /// order.
    fn missing(&self) -> Vec<(String, String)> {
        self.keys()
            .filter(|key| matches!(self.answers.get(key), Some(Answer::Missing)))
            .collect()
    }

    fn unavailable(&self) -> Vec<Unavailable> {
        let mut out: Vec<Unavailable> = self
            .keys()
            .filter_map(|(group, version)| {
                match self.answers.get(&(group.clone(), version.clone())) {
                    Some(Answer::Unavailable(reason)) => Some(Unavailable {
                        group,
                        version,
                        reason: reason.clone(),
                    }),
                    _ => None,
                }
            })
            .collect();
        out.sort_by(|a, b| (&a.group, &a.version).cmp(&(&b.group, &b.version)));
        out
    }

    fn keys(&self) -> impl Iterator<Item = (String, String)> + '_ {
        self.groups
            .iter()
            .flat_map(|g| g.versions.iter().map(|v| (g.name.clone(), v.clone())))
    }

    /// Read again only the group versions that answered 404, with backoff,
    /// until each answers or `DISCOVERY_SETTLE` elapses.
    async fn settle(mut self, client: &Client) -> Result<Discovery, FetchError> {
        let start = tokio::time::Instant::now();
        let mut delay = DISCOVERY_BACKOFF_START;
        loop {
            let missing = self.missing();
            if missing.is_empty() {
                let pass = self.pass();
                tracing::debug!(count = pass.resources.len(), "API resources discovered");
                return Ok(Discovery {
                    resources: pass.resources,
                    unavailable: pass.unavailable,
                });
            }
            let waited = start.elapsed();
            if waited >= DISCOVERY_SETTLE {
                return Err(FetchError::DiscoveryUnsettled {
                    missing: missing.iter().map(|(g, v)| path_of(g, v)).collect(),
                    waited,
                });
            }
            tracing::debug!(
                ?missing,
                "listed group versions answered 404, reading them again"
            );
            tokio::time::sleep(delay.min(DISCOVERY_SETTLE - waited)).await;
            delay = (delay * 2).min(DISCOVERY_BACKOFF_MAX);
            self.fetch(client, missing).await?;
        }
    }

    /// Collect the resources in walk order. Within a group the first
    /// version that serves a kind wins, because a group may serve some
    /// kinds only at an older version (operator.victoriametrics.com serves
    /// kinds at both v1 and v1beta1).
    fn pass(&self) -> DiscoveryPass {
        let mut pass = DiscoveryPass {
            unavailable: self.unavailable(),
            ..DiscoveryPass::default()
        };
        for g in &self.groups {
            let mut seen_kinds = HashSet::new();
            for version in &g.versions {
                match self.answers.get(&(g.name.clone(), version.clone())) {
                    Some(Answer::Served(resources)) => {
                        for (ar, scope) in resources {
                            if seen_kinds.insert(ar.kind.clone()) {
                                pass.resources.push((ar.clone(), scope.clone()));
                            }
                        }
                    }
                    Some(Answer::Missing) => pass.missing.push(path_of(&g.name, version)),
                    Some(Answer::Unavailable(_)) | None => {}
                }
            }
        }
        pass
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

fn path_of(group: &str, version: &str) -> String {
    if group.is_empty() {
        format!("/api/{version}")
    } else {
        format!("/apis/{group}/{version}")
    }
}

/// Ask `path` for the aggregated discovery document. A server without it
/// answers with the plain document, whose kind is `plain_kind`.
async fn root<Plain: serde::de::DeserializeOwned>(
    client: &Client,
    path: &str,
    plain_kind: &str,
) -> Result<Root<Plain>, FetchError> {
    let request = http::Request::get(path)
        .header(http::header::ACCEPT, ACCEPT_AGGREGATED_DISCOVERY_V2)
        .body(Vec::new())
        .map_err(|e| FetchError::DiscoveryError(kube::Error::HttpError(e)))?;
    let doc: serde_json::Value = client
        .request(request)
        .await
        .map_err(FetchError::DiscoveryError)?;
    let kind = doc.get("kind").and_then(serde_json::Value::as_str);
    let parsed = if kind == Some("APIGroupDiscoveryList") {
        serde_json::from_value(doc).map(Root::Aggregated)
    } else if kind == Some(plain_kind) || kind.is_none() {
        serde_json::from_value(doc).map(Root::Plain)
    } else {
        return Err(FetchError::DiscoveryError(kube::Error::Discovery(
            kube::error::DiscoveryError::MissingApiGroup(format!(
                "{path} answered with kind {}",
                kind.unwrap_or_default()
            )),
        )));
    };
    parsed.map_err(|e| FetchError::DiscoveryError(kube::Error::SerdeError(e)))
}

/// Read the plain document of one group version.
async fn read_group_version(
    client: &Client,
    group: &str,
    version: &str,
) -> Result<Answer, FetchError> {
    let gv = kube::core::GroupVersion::gv(group, version);
    match kube::discovery::pinned_group(client, &gv).await {
        Ok(ag) => Ok(Answer::Served(
            ag.versioned_resources(version)
                .into_iter()
                .filter(|(_, caps)| caps.supports_operation("list"))
                .map(|(ar, caps)| (ar, caps.scope))
                .collect(),
        )),
        Err(kube::Error::Api(r)) if r.code == 404 => Ok(Answer::Missing),
        Err(kube::Error::Api(r)) if r.code >= 500 => Ok(Answer::Unavailable(format!(
            "HTTP {}: {}",
            r.code, r.message
        ))),
        Err(e) => Err(FetchError::DiscoveryError(e)),
    }
}

/// Discover a single API group (`""` for the core group) from its own
/// documents, one per version, as the API server serves them now. Group
/// versions that return 404 are omitted from `resources` and recorded in
/// `missing` so the caller receives any versions that already respond.
pub(crate) async fn discover_group(
    client: &Client,
    group: &str,
) -> Result<DiscoveryPass, FetchError> {
    let mut round = Round {
        groups: Vec::new(),
        answers: HashMap::new(),
    };
    let mut walk = Vec::new();
    if group.is_empty() {
        let core = client
            .list_core_api_versions()
            .await
            .map_err(FetchError::DiscoveryError)?;
        round.add_plain("", Some("v1"), core.versions, &mut walk);
    } else {
        let groups = client
            .list_api_groups()
            .await
            .map_err(FetchError::DiscoveryError)?;
        let Some(g) = groups.groups.into_iter().find(|g| g.name == group) else {
            return Err(FetchError::DiscoveryError(kube::Error::Discovery(
                kube::error::DiscoveryError::MissingApiGroup(group.to_string()),
            )));
        };
        let versions = g.versions.into_iter().map(|v| v.version).collect();
        let preferred = g.preferred_version.map(|v| v.version);
        round.add_plain(&g.name, preferred.as_deref(), versions, &mut walk);
    }
    round.fetch(client, walk).await?;
    let pass = round.pass();
    if !pass.missing.is_empty() {
        tracing::debug!(missing = ?pass.missing, "group versions answered 404");
    }
    Ok(pass)
}

/// Merge a fresh discovery pass into an existing cache by `(group, kind)`.
///
/// Kubernetes rebuilds its aggregated discovery document after CRD writes and
/// can transiently omit unrelated groups, so a refresh preserves kinds the
/// cluster previously served.
///
/// When every listed group version responded, fresh entries replace cached
/// ones so kinds track preferred-version changes. When the pass skipped a
/// group version that answered 404 or whose API did not answer, cached
/// entries take precedence and the pass only adds missing `(group, kind)`
/// keys, so a skipped version does not downgrade a kind to an older one.
pub(crate) fn merge_discovery(
    existing: &[(ApiResource, Scope)],
    fresh: DiscoveryPass,
) -> Vec<(ApiResource, Scope)> {
    let key = |ar: &ApiResource| (ar.group.clone(), ar.kind.clone());
    let (mut merged, rest) = if fresh.missing.is_empty() && fresh.unavailable.is_empty() {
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
    let fresh = if group.is_empty() {
        let pass = discover_group(client, group).await?;
        if !pass.missing.is_empty() {
            return Err(FetchError::DiscoveryUnsettled {
                missing: pass.missing,
                waited: Duration::ZERO,
            });
        }
        Discovery {
            resources: pass.resources,
            unavailable: pass.unavailable,
        }
    } else {
        discover_groups(client, &[group]).await?
    };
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

    const RBAC_V1: &str = "/apis/rbac.authorization.k8s.io/v1";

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

    fn gets(api: &crate::cluster::fake_api::FakeApi, path: &str) -> usize {
        let line = format!("GET {path}");
        api.requests().iter().filter(|r| **r == line).count()
    }

    /// Return each resource as `group/version kind plural scope`, sorted.
    fn described(resources: &[(ApiResource, Scope)]) -> Vec<String> {
        let mut out: Vec<String> = resources
            .iter()
            .map(|(ar, scope)| format!("{} {} {} {:?}", ar.api_version, ar.kind, ar.plural, scope))
            .collect();
        out.sort();
        out
    }

    /// The aggregated document and the walk of the plain documents find the
    /// same kinds. The aggregated form takes two requests, `/api` and
    /// `/apis`, and the walk one more for each group version.
    #[tokio::test]
    async fn aggregated_and_plain_discovery_find_the_same_kinds() {
        use crate::cluster::fake_api::FakeApi;
        let aggregated = FakeApi::new([]);
        let from_aggregated = discover_resources(&aggregated.client()).await.unwrap();
        let plain = FakeApi::new([]);
        plain.legacy_discovery();
        let from_plain = discover_resources(&plain.client()).await.unwrap();

        assert!(!from_aggregated.is_empty());
        assert_eq!(described(&from_aggregated), described(&from_plain));
        assert_eq!(
            aggregated.requests(),
            vec!["GET /api".to_string(), "GET /apis".to_string()]
        );
        let walked = plain
            .requests()
            .iter()
            .filter(|r| r.starts_with("GET /api/") || r.starts_with("GET /apis/"))
            .count();
        assert!(walked > 2, "{:?}", plain.requests());
    }

    /// A group version that `/apis` lists but that answers 404, as a CRD's
    /// group can for a moment after the CRD is Established on a server
    /// without aggregated discovery, is fetched again until it answers.
    /// The walk reads only that group version again.
    #[tokio::test(start_paused = true)]
    async fn discovery_waits_for_a_listed_group_version_that_404s() {
        use crate::cluster::fake_api::FakeApi;
        let api = FakeApi::new([]);
        api.legacy_discovery();
        api.fail_next(RBAC_V1, 2, 404);
        let found = discover_resources(&api.client()).await.unwrap();
        assert!(found.iter().any(|(ar, _)| ar.kind == "ClusterRole"));
        assert_eq!(gets(&api, RBAC_V1), 3);
        assert_eq!(gets(&api, "/api/v1"), 1);
        assert_eq!(gets(&api, "/apis/apps/v1"), 1);
        assert_eq!(gets(&api, "/apis"), 1);
    }

    /// A group version that keeps answering 404 ends discovery after
    /// `DISCOVERY_SETTLE`, and the error names it.
    #[tokio::test(start_paused = true)]
    async fn discovery_that_never_settles_names_the_group_version() {
        use crate::cluster::fake_api::FakeApi;
        let api = FakeApi::new([]);
        api.legacy_discovery();
        api.fail_next(RBAC_V1, u32::MAX, 404);
        let start = tokio::time::Instant::now();
        let err = discover_resources(&api.client()).await.unwrap_err();
        let waited = start.elapsed();
        assert!(
            waited >= DISCOVERY_SETTLE && waited <= DISCOVERY_SETTLE + DISCOVERY_BACKOFF_MAX,
            "{waited:?}"
        );
        let msg = err.to_string();
        assert!(msg.contains("rbac.authorization.k8s.io/v1"), "{msg}");
        assert!(msg.contains("404"), "{msg}");
    }

    /// Only a 404 is waited out. Other failures have already been through
    /// the transport's retries, so discovery reports them at once.
    #[tokio::test(start_paused = true)]
    async fn discovery_reports_other_failures_at_once() {
        use crate::cluster::fake_api::FakeApi;
        let api = FakeApi::new([]);
        api.legacy_discovery();
        api.fail_next(RBAC_V1, u32::MAX, 403);
        let start = tokio::time::Instant::now();
        assert!(discover_resources(&api.client()).await.is_err());
        assert_eq!(start.elapsed(), Duration::ZERO);
        assert_eq!(gets(&api, RBAC_V1), 1);
    }

    /// A group version whose API does not answer, in the aggregated
    /// document (`Stale`) or in the walk (503), is named at once. The
    /// lenient discovery keeps every other kind, and the strict one
    /// refuses without waiting.
    #[tokio::test(start_paused = true)]
    async fn an_unavailable_group_version_is_named_without_waiting() {
        use crate::cluster::fake_api::FakeApi;
        for legacy in [false, true] {
            let api = FakeApi::new([]);
            if legacy {
                api.legacy_discovery();
            }
            api.fail_next(RBAC_V1, u32::MAX, 503);
            let start = tokio::time::Instant::now();

            let found = discover_available(&api.client()).await.unwrap();
            assert!(found.iter().any(|(ar, _)| ar.kind == "ConfigMap"));
            assert!(!found.iter().any(|(ar, _)| ar.kind == "ClusterRole"));
            let names: Vec<String> = found
                .unavailable()
                .iter()
                .map(ToString::to_string)
                .collect();
            assert_eq!(
                names,
                vec!["rbac.authorization.k8s.io/v1"],
                "legacy {legacy}"
            );

            let err = discover_resources(&api.client()).await.unwrap_err();
            assert!(
                matches!(&err, FetchError::ApiUnavailable { unavailable } if unavailable.len() == 1),
                "{err}"
            );
            assert!(
                err.to_string().contains("`rbac.authorization.k8s.io/v1`"),
                "{err}"
            );
            assert_eq!(start.elapsed(), Duration::ZERO, "legacy {legacy}");
        }
    }

    /// Kix's own group is never optional, so lenient discovery refuses when
    /// it does not answer.
    #[tokio::test]
    async fn an_unavailable_kix_group_is_refused() {
        use crate::cluster::fake_api::FakeApi;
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

    /// An unavailable group version stops only a caller that needs a kind
    /// of its group that discovery could not find.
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

    /// The targeted fetch behind refresh-on-miss keeps the versions of a
    /// group that answer when another one 404s.
    #[tokio::test(start_paused = true)]
    async fn group_discovery_skips_a_version_that_404s() {
        use crate::cluster::fake_api::FakeApi;
        let api = FakeApi::new([]);
        api.legacy_discovery();
        api.fail_next(RBAC_V1, u32::MAX, 404);
        let found = discover_group(&api.client(), "rbac.authorization.k8s.io")
            .await
            .unwrap();
        assert!(found.resources.is_empty());
        assert_eq!(found.missing, vec![RBAC_V1.to_string()]);
        let core = discover_group(&api.client(), "").await.unwrap();
        assert!(core.resources.iter().any(|(ar, _)| ar.kind == "ConfigMap"));
    }

    const TWO_V1: &str = "/apis/example.kix.test/v1";
    const TWO_V1BETA1: &str = "/apis/example.kix.test/v1beta1";

    /// Return `(kind, version)` pairs for resources in `TWO_VERSION_GROUP`, sorted.
    fn versions_of(resources: &[(ApiResource, Scope)]) -> Vec<(String, String)> {
        let mut v: Vec<(String, String)> = resources
            .iter()
            .filter(|(ar, _)| ar.group == crate::cluster::fake_api::TWO_VERSION_GROUP)
            .map(|(ar, _)| (ar.kind.clone(), ar.version.clone()))
            .collect();
        v.sort();
        v
    }

    fn pair(kind: &str, version: &str) -> (String, String) {
        (kind.to_string(), version.to_string())
    }

    /// A group's preferred version is fetched first, and the first version
    /// that serves a kind wins: `Gizmo` at v1, `Gadget` from v1beta1.
    #[tokio::test]
    async fn group_discovery_walks_the_preferred_version_first() {
        use crate::cluster::fake_api::{FakeApi, TWO_VERSION_GROUP};
        let api = FakeApi::new([]);
        let walk = discover_group(&api.client(), TWO_VERSION_GROUP)
            .await
            .unwrap();
        assert_eq!(
            versions_of(&walk.resources),
            vec![pair("Gadget", "v1beta1"), pair("Gizmo", "v1")]
        );
        let order: Vec<String> = api
            .requests()
            .into_iter()
            .filter(|r| r.ends_with(TWO_V1) || r.ends_with(TWO_V1BETA1))
            .collect();
        assert_eq!(
            order,
            vec![format!("GET {TWO_V1}"), format!("GET {TWO_V1BETA1}")]
        );
    }

    /// When the preferred version returns 404, the pass keeps resources served
    /// by other versions (including `Gizmo` at `v1beta1`) and records the
    /// skipped path.
    #[tokio::test]
    async fn group_discovery_keeps_the_versions_that_answer() {
        use crate::cluster::fake_api::{FakeApi, TWO_VERSION_GROUP};
        let api = FakeApi::new([]);
        api.fail_next(TWO_V1, u32::MAX, 404);
        let walk = discover_group(&api.client(), TWO_VERSION_GROUP)
            .await
            .unwrap();
        assert_eq!(
            versions_of(&walk.resources),
            vec![pair("Gadget", "v1beta1"), pair("Gizmo", "v1beta1")]
        );
        assert_eq!(walk.missing, vec![TWO_V1.to_string()]);
    }

    /// A walk that skipped the preferred version does not move a cached kind
    /// to the older version, but still adds a kind the cache lacks. A
    /// complete walk replaces the cached entry.
    #[tokio::test]
    async fn a_partial_walk_does_not_downgrade_a_cached_kind() {
        use crate::cluster::fake_api::{FakeApi, TWO_VERSION_GROUP};
        let api = FakeApi::new([]);
        let complete = discover_group(&api.client(), TWO_VERSION_GROUP)
            .await
            .unwrap();
        let cached: Vec<(ApiResource, Scope)> = complete
            .resources
            .iter()
            .filter(|(ar, _)| ar.kind == "Gizmo")
            .cloned()
            .collect();

        api.fail_next(TWO_V1, 1, 404);
        let partial = discover_group(&api.client(), TWO_VERSION_GROUP)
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
