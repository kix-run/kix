//! Whether the build of a consumer cluster stays inside what its platform
//! grants it now.
//!
//! A platform lists its consumers in its definition (`consumers.<name>`). Its
//! Activation record carries each one's grant under
//! `spec.consumers.<name>.grant`: the namespaces the consumer may use, how
//! many, and the cluster-scoped objects it may own. A consumer's build is
//! checked against the grant in its own copy of the interface file
//! (`kix/lib/eval/consumers.nix`). That copy can be older than what the
//! platform runs, or edited, so [`check`] compares the build with the grant in
//! the platform's current record. It runs wherever a build of a definition is
//! about to be applied: plan, deploy, rollback, and the operator.
//!
//! The check reads every object the build makes. It does not read what a
//! deploy deletes, because Kix deletes only objects this Kix cluster made. A
//! consumer can therefore remove objects from a namespace it has lost.
//!
//! When the record says that the build is outside the grant, the check
//! refuses. When no record says what the grant is, the check returns
//! [`Unchecked`] for the caller to show, and the deploy goes on.

use std::collections::BTreeMap;

use kube::api::DynamicObject;
use kube::client::Client;
use serde::Deserialize;
use thiserror::Error;

use super::activation::{self, Record, RecordsError};
use super::errors::api_error;
use crate::eval::store_graph::StoreGraph;
use crate::manifest::keys::ACTIVATIONS_CRD;
use crate::manifest::types::{CLUSTER_SCOPED, ResourceId};

/// How many objects a refusal names for one reason before it counts the rest.
const LISTED: usize = 10;

/// What a platform's record says a consumer may deploy.
#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Grant {
    /// The namespaces, by pattern: an exact name, a prefix such as `acme-*`,
    /// or `*`.
    namespaces: BTreeMap<String, NamespaceGrant>,
    /// Namespaces of the platform that a pattern also matches.
    #[serde(default)]
    platform_namespaces: Vec<String>,
    /// For the holder of `*`, the patterns of the other consumers.
    #[serde(default)]
    claimed_namespaces: Vec<String>,
    /// The cluster-scoped objects the consumer may own.
    #[serde(default)]
    cluster_scoped: Vec<ScopedObject>,
}

#[derive(Debug, Clone, Default, PartialEq, Deserialize)]
struct NamespaceGrant {
    /// The most namespaces a build may make under the pattern.
    max: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Deserialize)]
struct ScopedObject {
    kind: String,
    name: String,
}

/// Return whether the namespace pattern `pattern` matches `namespace`.
fn matches(pattern: &str, namespace: &str) -> bool {
    match pattern.strip_suffix('*') {
        Some(prefix) => namespace.starts_with(prefix),
        None => pattern == namespace,
    }
}

impl Grant {
    /// Return why `namespace` is not the consumer's, or `None` when it is.
    fn refuses_namespace(&self, namespace: &str, build: &ConsumerBuild) -> Option<String> {
        if self.platform_namespaces.iter().any(|n| n == namespace) {
            return Some(format!(
                "namespace {namespace} belongs to '{}'",
                build.platform
            ));
        }
        if !self.namespaces.keys().any(|p| matches(p, namespace)) {
            let granted: Vec<&str> = self.namespaces.keys().map(String::as_str).collect();
            return Some(format!(
                "namespace {namespace} matches none of the namespaces granted to '{}' ({})",
                build.consumer,
                granted.join(", ")
            ));
        }
        let claimed = self
            .claimed_namespaces
            .iter()
            .find(|p| matches(p, namespace))?;
        Some(format!(
            "namespace {namespace} is granted to another consumer of '{}' ({claimed})",
            build.platform
        ))
    }

    /// Return why the consumer may not deploy `object`, or `None` when it
    /// may.
    fn refuses(&self, object: &ResourceId, build: &ConsumerBuild) -> Option<String> {
        if object.namespace != CLUSTER_SCOPED {
            return self.refuses_namespace(&object.namespace, build);
        }
        if is_namespace(object) {
            return self.refuses_namespace(&object.name, build);
        }
        let granted = self
            .cluster_scoped
            .iter()
            .any(|o| o.kind == object.kind && o.name == object.name);
        (!granted).then(|| {
            format!(
                "'{}' grants '{}' none of these cluster-scoped objects",
                build.platform, build.consumer
            )
        })
    }

    /// Return one line for each reason `build` is outside the grant: the
    /// objects that share a reason, and each pattern under which the build
    /// makes too many namespaces.
    fn problems(&self, build: &ConsumerBuild) -> Vec<String> {
        let mut by_reason: BTreeMap<String, Vec<&ResourceId>> = BTreeMap::new();
        for object in &build.objects {
            if let Some(why) = self.refuses(object, build) {
                by_reason.entry(why).or_default().push(object);
            }
        }
        let outside = by_reason
            .iter()
            .map(|(why, objects)| format!("{why}: {}", listed(objects)));
        let over = self.namespaces.iter().filter_map(|(pattern, limit)| {
            let max = limit.max?;
            let made: Vec<&str> = build
                .objects
                .iter()
                .filter(|o| is_namespace(o) && matches(pattern, &o.name))
                .map(|o| o.name.as_str())
                .collect();
            (made.len() > max).then(|| {
                format!(
                    "{} namespaces match {pattern} ({}), and '{}' allows at most {max}",
                    made.len(),
                    made.join(", "),
                    build.platform
                )
            })
        });
        outside.chain(over).collect()
    }
}

fn is_namespace(object: &ResourceId) -> bool {
    object.group.is_empty() && object.kind == "Namespace"
}

/// Return `object` as a message names it: `Kind namespace/name`.
fn shown(object: &ResourceId) -> String {
    let ResourceId {
        kind,
        namespace,
        name,
        ..
    } = object;
    if namespace == CLUSTER_SCOPED {
        format!("{kind} {name}")
    } else {
        format!("{kind} {namespace}/{name}")
    }
}

/// Return `objects` as a message lists them, the first [`LISTED`] by name.
fn listed(objects: &[&ResourceId]) -> String {
    let named: Vec<String> = objects.iter().take(LISTED).map(|o| shown(o)).collect();
    let named = named.join(", ");
    match objects.len().saturating_sub(LISTED) {
        0 => named,
        more => format!("{named}, and {more} more"),
    }
}

/// The build of a cluster that loads a platform's interface file.
#[derive(Debug, Clone)]
pub struct ConsumerBuild {
    cluster: String,
    platform: String,
    consumer: String,
    /// The interface file the build loads, as a message names it.
    interface: String,
    /// Whether the build is that of an earlier deploy a rollback applies again.
    rollback: bool,
    /// Every object the build makes but its own Activation record, sorted.
    objects: Vec<ResourceId>,
}

impl ConsumerBuild {
    /// Return the consumer build that `graph` is, or `None` when it loads no
    /// interface file.
    pub fn of(graph: &StoreGraph) -> Option<Self> {
        let manifest = graph.record()?;
        let record: DynamicObject = serde_json::from_value(manifest.clone()).ok()?;
        // The library lets a cluster load one platform's interface.
        let (platform, pinned) = Record::of(&record).interfaces.into_iter().next()?;
        let own = ResourceId::from_value(manifest);
        let mut objects: Vec<ResourceId> = graph.made().into_iter().filter(|o| *o != own).collect();
        objects.sort();
        Some(ConsumerBuild {
            cluster: graph.cluster_name.clone(),
            platform,
            consumer: pinned.consumer,
            interface: match &pinned.path {
                Some(path) => format!("the interface file (`{path}`)"),
                None => "the interface file".to_string(),
            },
            rollback: false,
            objects,
        })
    }

    /// Return the build as one a rollback applies again, whose refusal gives
    /// advice for a rollback.
    pub fn rolled_back(self) -> Self {
        ConsumerBuild {
            rollback: true,
            ..self
        }
    }
}

/// Why nothing on the Kubernetes cluster says what a consumer may deploy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum NoAnswer {
    /// The platform has no current record: it was never deployed here with
    /// Kix, or its first deploy did not finish.
    NoLiveDeploy,
    /// The platform's record does not hold what its build grants, because an
    /// older Kix built the platform or submitted its record.
    NoGrant,
    /// The account may not read the platform's records.
    Forbidden,
}

/// A build that [`check`] could not compare with its platform's grant. Its
/// text is the warning a command shows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Unchecked {
    cluster: String,
    platform: String,
    consumer: String,
    why: NoAnswer,
}

impl std::fmt::Display for Unchecked {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let Unchecked {
            cluster,
            platform,
            consumer,
            why,
        } = self;
        let (why, next) = match why {
            NoAnswer::NoLiveDeploy => (
                format!("'{platform}' has no current deployment record on this Kubernetes cluster"),
                format!(
                    "Deploy '{platform}' first, or check that this is the right Kubernetes cluster."
                ),
            ),
            NoAnswer::NoGrant => (
                format!(
                    "the live deploy of '{platform}' comes from an older version of Kix, which does not record the grant"
                ),
                format!(
                    "To turn the check on, update Kix where '{platform}' is built and deployed, then deploy '{platform}' again."
                ),
            ),
            NoAnswer::Forbidden => (
                format!(
                    "this account may not read the deployment records of '{platform}' (403 Forbidden)"
                ),
                format!("Grant it `list` permission on `{ACTIVATIONS_CRD}`."),
            ),
        };
        write!(
            f,
            "could not check '{cluster}' against what platform '{platform}' now grants consumer '{consumer}': {why}. {next}"
        )
    }
}

/// Why a consumer's build may not be applied.
#[derive(Debug, Error)]
pub enum GrantError {
    /// The build makes objects the platform does not grant.
    #[error("{}", outside(.build, .problems))]
    Outside {
        build: Box<ConsumerBuild>,
        problems: Vec<String>,
    },
    /// The platform's live deploy does not have this consumer.
    #[error(
        "[K8306] platform '{platform}' has no consumer '{consumer}' in its live deploy, and cluster '{cluster}' was built as that consumer\n  \
         Nothing was applied to the cluster.\n\n  \
         Next:\n    \
         Ask the team that runs '{platform}' whether consumer '{consumer}' was renamed, was removed, or is not deployed yet.\n    \
         - Renamed: replace {interface} with the file that '{platform}' writes for the new name, and deploy '{cluster}' again.\n    \
         - Otherwise: run this command again once the live deploy of '{platform}' has consumer '{consumer}'."
    )]
    NotAConsumer {
        cluster: String,
        platform: String,
        consumer: String,
        interface: String,
    },
    /// The grant has a shape this version of Kix does not know.
    #[error(
        "[K8306] this version of Kix cannot read what platform '{platform}' grants consumer '{consumer}' ({source}), likely because a newer version of Kix built '{platform}'\n  \
         Nothing was applied to the cluster.\n\n  \
         Next:\n    \
         Upgrade Kix, and the Kix operator if it deploys '{cluster}'. Then try again."
    )]
    Unreadable {
        cluster: String,
        platform: String,
        consumer: String,
        source: serde_json::Error,
    },
    /// Reading the platform's records failed for another reason than
    /// permission.
    #[error(
        "could not read the deployment records of platform '{platform}' to check what cluster '{cluster}' may deploy\n  \
         Nothing was applied to the cluster.\n\n  \
         Kubernetes API error:\n    {}\n\n  \
         Next:\n    \
         Check the credentials, and that the API server is reachable.",
        api_error(&.source.source)
    )]
    Read {
        cluster: String,
        platform: String,
        source: Box<RecordsError>,
    },
}

impl GrantError {
    /// Return `true` when the check could not run, so that a later try may
    /// pass with the same build.
    pub fn is_unread(&self) -> bool {
        matches!(self, GrantError::Read { .. })
    }
}

/// Return the message of [`GrantError::Outside`].
fn outside(build: &ConsumerBuild, problems: &[String]) -> String {
    let ConsumerBuild {
        cluster,
        platform,
        consumer,
        interface,
        rollback,
        ..
    } = build;
    let leave_out = if *rollback {
        format!("roll back to a deployment without them, or change '{cluster}' and deploy it")
    } else {
        format!(
            "update {interface} to the current one of '{platform}', remove the objects from '{cluster}', and deploy it again"
        )
    };
    let lines: Vec<String> = problems.iter().map(|p| format!("    - {p}")).collect();
    format!(
        "[K8306] this build of '{cluster}' is outside what platform '{platform}' grants it\n  \
         Nothing was applied to the cluster.\n\n  \
         Not granted:\n{}\n\n  \
         Why:\n    \
         Kix checked the build against its own copy of {interface}. That copy does not match the live deploy of '{platform}'.\n\n  \
         Next (choose one):\n    \
         - To keep these objects, ask the team that runs '{platform}' whether consumer '{consumer}' may have them. Once the live deploy of '{platform}' grants them, run this command again.\n    \
         - To leave them out, {leave_out}.",
        lines.join("\n")
    )
}

/// Refuse `build` when it is outside what its platform's current record on
/// the cluster behind `client` grants, or when that record does not list the
/// consumer. Return [`Unchecked`] when nothing there says what the grant is.
pub async fn check(
    client: &Client,
    build: &ConsumerBuild,
) -> Result<Option<Unchecked>, GrantError> {
    let ConsumerBuild {
        cluster,
        platform,
        consumer,
        interface,
        ..
    } = build;
    let unchecked = |why| {
        Ok(Some(Unchecked {
            cluster: cluster.clone(),
            platform: platform.clone(),
            consumer: consumer.clone(),
            why,
        }))
    };
    let record = match activation::read_current(client, platform).await {
        Ok(Some(record)) => record,
        Ok(None) => return unchecked(NoAnswer::NoLiveDeploy),
        Err(e) if e.forbidden() => return unchecked(NoAnswer::Forbidden),
        Err(source) => {
            return Err(GrantError::Read {
                cluster: cluster.clone(),
                platform: platform.clone(),
                source: Box::new(source),
            });
        }
    };
    if !record.has_build_spec {
        return unchecked(NoAnswer::NoGrant);
    }
    if !record.published_interfaces.contains_key(consumer) {
        return Err(GrantError::NotAConsumer {
            cluster: cluster.clone(),
            platform: platform.clone(),
            consumer: consumer.clone(),
            interface: interface.clone(),
        });
    }
    let Some(grant) = record.grants.get(consumer) else {
        return unchecked(NoAnswer::NoGrant);
    };
    let grant: Grant =
        serde_json::from_value(grant.clone()).map_err(|source| GrantError::Unreadable {
            cluster: cluster.clone(),
            platform: platform.clone(),
            consumer: consumer.clone(),
            source,
        })?;
    let problems = grant.problems(build);
    if problems.is_empty() {
        return Ok(None);
    }
    Err(GrantError::Outside {
        build: Box::new(build.clone()),
        problems,
    })
}

#[cfg(test)]
mod tests {
    use serde_json::{Value, json};

    use super::*;
    use crate::cluster::fake_api::FakeApi;
    use crate::manifest::keys;
    use crate::manifest::lifecycle::PHASE_ACTIVE;

    const COPY: &str = "kix-interface/prod.json";

    fn core(kind: &str, namespace: &str, name: &str) -> ResourceId {
        ResourceId::new("", kind, namespace, name)
    }

    /// The build of `acme-prod`, consumer `acme` of platform `prod`, that
    /// makes `objects`.
    fn build(objects: impl IntoIterator<Item = ResourceId>) -> ConsumerBuild {
        ConsumerBuild {
            cluster: "acme-prod".into(),
            platform: "prod".into(),
            consumer: "acme".into(),
            interface: format!("the interface file (`{COPY}`)"),
            rollback: false,
            objects: objects.into_iter().collect(),
        }
    }

    /// The current record of platform `prod` with `consumers` as its
    /// `spec.consumers`.
    fn platform(consumers: Value) -> Value {
        json!({
            "apiVersion": keys::API_VERSION,
            "kind": "Activation",
            "metadata": {
                "name": "prod-1",
                "labels": {
                    "app.kubernetes.io/managed-by": "kix",
                    keys::CLUSTER_LABEL: "prod",
                },
            },
            "spec": { "instances": {}, "consumers": consumers },
            "status": { "phase": PHASE_ACTIVE },
        })
    }

    /// The path of the request that lists Activation records.
    fn records_path() -> String {
        format!("/apis/{}/activations", keys::API_VERSION)
    }

    /// `spec.consumers` with `grant` for `acme`.
    fn granting(grant: Value) -> Value {
        json!({ "acme": { "interface": "/nix/store/x.json", "sha256": "aa", "grant": grant } })
    }

    fn acme_apps() -> Value {
        json!({
            "namespaces": { "acme-*": {} },
            "platformNamespaces": [],
            "claimedNamespaces": [],
            "clusterScoped": [],
        })
    }

    async fn checked(
        record: Value,
        build: &ConsumerBuild,
    ) -> Result<Option<Unchecked>, GrantError> {
        check(&FakeApi::new([record]).client(), build).await
    }

    /// The refusal of `build` under `grant`.
    async fn refusal(grant: Value, build: &ConsumerBuild) -> String {
        checked(platform(granting(grant)), build)
            .await
            .expect_err("the build is outside the grant")
            .to_string()
    }

    #[tokio::test]
    async fn a_build_inside_the_grant_passes() {
        let mut grant = acme_apps();
        grant["clusterScoped"] = json!([{ "kind": "ClusterRole", "name": "acme-reader" }]);
        let build = build([
            core("Namespace", CLUSTER_SCOPED, "acme-app"),
            core("ConfigMap", "acme-app", "web"),
            ResourceId::new(
                "rbac.authorization.k8s.io",
                "ClusterRole",
                CLUSTER_SCOPED,
                "acme-reader",
            ),
        ]);
        assert_eq!(
            checked(platform(granting(grant)), &build).await.unwrap(),
            None
        );
    }

    /// The build passed the check against its own copy, which was older than
    /// the live grant or edited. The live grant decides.
    #[tokio::test]
    async fn every_object_outside_the_live_grant_is_listed() {
        let build = build([
            core("Namespace", CLUSTER_SCOPED, "other-team"),
            core("ConfigMap", "other-team", "web"),
            core("ConfigMap", "acme-app", "web"),
            ResourceId::new(
                "rbac.authorization.k8s.io",
                "ClusterRole",
                CLUSTER_SCOPED,
                "acme-reader",
            ),
        ]);
        let text = refusal(acme_apps(), &build).await;
        assert!(
            text.starts_with(
                "[K8306] this build of 'acme-prod' is outside what platform 'prod' grants it\n  Nothing was applied to the cluster.\n\n  Not granted:\n    \
                 - 'prod' grants 'acme' none of these cluster-scoped objects: ClusterRole acme-reader\n    \
                 - namespace other-team matches none of the namespaces granted to 'acme' (acme-*): Namespace other-team, ConfigMap other-team/web\n\n"
            ),
            "{text}"
        );
        assert!(text.contains(COPY), "{text}");
        assert!(
            text.contains("remove the objects from 'acme-prod'"),
            "{text}"
        );

        let text = refusal(acme_apps(), &build.rolled_back()).await;
        assert!(
            text.contains("roll back to a deployment without them"),
            "{text}"
        );
    }

    /// The holder of `*` may use neither a namespace of the platform nor one
    /// that another consumer's pattern matches.
    #[tokio::test]
    async fn the_wildcard_leaves_out_what_others_hold() {
        let grant = json!({
            "namespaces": { "*": {} },
            "platformNamespaces": ["kube-system"],
            "claimedNamespaces": ["globex-*"],
            "clusterScoped": [],
        });
        let inside = build([core("ConfigMap", "anything", "web")]);
        let record = platform(granting(grant.clone()));
        assert_eq!(checked(record, &inside).await.unwrap(), None);
        let outside = build([
            core("ConfigMap", "kube-system", "web"),
            core("ConfigMap", "globex-app", "web"),
        ]);
        let text = refusal(grant, &outside).await;
        assert!(
            text.contains("namespace kube-system belongs to 'prod'"),
            "{text}"
        );
        assert!(
            text.contains(
                "namespace globex-app is granted to another consumer of 'prod' (globex-*)"
            ),
            "{text}"
        );
    }

    /// `max` counts the namespaces the build makes under the pattern, with
    /// an exact name inside it.
    #[tokio::test]
    async fn too_many_namespaces_are_refused() {
        let grant =
            |max: u32| json!({ "namespaces": { "acme-*": { "max": max }, "acme-app": {} } });
        let two = build([
            core("Namespace", CLUSTER_SCOPED, "acme-app"),
            core("Namespace", CLUSTER_SCOPED, "acme-jobs"),
        ]);
        assert_eq!(
            checked(platform(granting(grant(2))), &two).await.unwrap(),
            None
        );
        let text = refusal(grant(1), &two).await;
        assert!(
            text.contains(
                "- 2 namespaces match acme-* (acme-app, acme-jobs), and 'prod' allows at most 1\n"
            ),
            "{text}"
        );
    }

    #[tokio::test]
    async fn a_long_list_is_cut() {
        let many = build((0..13).map(|n| core("ConfigMap", "other", &format!("c{n}"))));
        let text = refusal(acme_apps(), &many).await;
        assert_eq!(text.matches("ConfigMap other/").count(), LISTED, "{text}");
        assert!(text.contains(", and 3 more\n"), "{text}");
    }

    #[tokio::test]
    async fn a_platform_without_the_consumer_refuses() {
        let globex = json!({ "globex": { "interface": "/nix/store/x.json", "sha256": "aa" } });
        let err = checked(platform(globex), &build([])).await.unwrap_err();
        assert!(matches!(err, GrantError::NotAConsumer { .. }), "{err}");
        assert!(!err.is_unread());
        assert!(err.to_string().contains("has no consumer 'acme'"), "{err}");
    }

    /// Nothing on the cluster says what the grant is: the deploy goes on with
    /// a warning that says so.
    #[tokio::test]
    async fn a_grant_no_record_holds_is_a_warning() {
        let outside = build([core("ConfigMap", "other-team", "web")]);
        let warning = |checked: Option<Unchecked>| checked.expect("a warning").to_string();

        let none = check(&FakeApi::new([]).client(), &outside).await.unwrap();
        assert!(
            warning(none).contains("has no current deployment record on this Kubernetes cluster")
        );

        let older = json!({ "acme": { "interface": "/nix/store/x.json", "sha256": "aa" } });
        let text = warning(checked(platform(older), &outside).await.unwrap());
        assert!(text.contains("from an older version of Kix"), "{text}");

        // A record an older Kix submitted for the operator has no
        // `spec.consumers` at all.
        let mut submitted = platform(json!({}));
        submitted["spec"] = json!({ "cluster": "prod" });
        let text = warning(checked(submitted, &outside).await.unwrap());
        assert!(text.contains("from an older version of Kix"), "{text}");

        let api = FakeApi::new([platform(granting(acme_apps()))]);
        api.fail_next(&records_path(), 1, 403);
        let text = warning(check(&api.client(), &outside).await.unwrap());
        assert!(text.contains("403 Forbidden"), "{text}");
    }

    /// A read that fails for another reason stops the deploy: the platform
    /// may well refuse the build.
    #[tokio::test]
    async fn an_unread_record_stops_the_deploy() {
        let api = FakeApi::new([platform(granting(acme_apps()))]);
        api.fail_next(&records_path(), 20, 500);
        let err = check(&api.client(), &build([])).await.unwrap_err();
        assert!(err.is_unread(), "{err}");
    }

    /// A grant of a shape this version does not know is not read as an empty
    /// or a full one.
    #[tokio::test]
    async fn an_unknown_grant_refuses() {
        let grant = json!({ "namespaces": ["acme-*"] });
        let text = refusal(grant, &build([])).await;
        assert!(text.contains("Upgrade Kix"), "{text}");
    }

    /// A graph is a consumer's when its record names an interface. Its own
    /// record is not one of the objects a grant must cover, and another
    /// Activation record is.
    #[test]
    fn the_objects_leave_out_only_the_builds_own_record() {
        let mut graph = crate::plan::fixtures::bundle_test();
        assert!(ConsumerBuild::of(&graph).is_none(), "it loads no interface");
        let path = graph.activation_path.clone();
        let record = &mut graph.resources.get_mut(&path).unwrap().manifest;
        record["spec"]["interfaces"] =
            json!({ "prod": { "consumer": "acme", "path": COPY, "sha256": "aa" } });
        let mut other = record.clone();
        let own = ResourceId::from_value(record);
        other["metadata"]["name"] = json!("another");
        let foreign = ResourceId::from_value(&other);
        let place = std::path::PathBuf::from("/nix/store/other");
        graph.resources.insert(
            place.clone(),
            crate::eval::store_graph::ResourceNode {
                store_path: place,
                manifest: other,
            },
        );
        let build = ConsumerBuild::of(&graph).unwrap();
        assert_eq!(
            (build.platform.as_str(), build.consumer.as_str()),
            ("prod", "acme")
        );
        assert!(!build.objects.contains(&own));
        assert!(build.objects.contains(&foreign));
        assert!(build.objects.len() > 1);
        assert_eq!(build.interface, format!("the interface file (`{COPY}`)"));

        // The library records no path for a file outside the project, such as
        // one from another flake input. The build is still a consumer's.
        let record = &mut graph.resources.get_mut(&path).unwrap().manifest;
        record["spec"]["interfaces"]["prod"]["path"] = Value::Null;
        let build = ConsumerBuild::of(&graph).expect("a consumer's build");
        assert_eq!(build.interface, "the interface file");
    }
}
