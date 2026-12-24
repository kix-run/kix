//! Whether the build of a consumer cluster stays inside what its platform
//! grants it now.
//!
//! A platform lists its consumers in its definition (`consumers.<name>`). Its
//! Activation record carries each one's grant under
//! `spec.consumers.<name>.grant`: the namespaces the consumer may use, how
//! many, their Pod Security level, quota and LimitRange, and the cluster-scoped objects it
//! may own. A consumer's build is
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
//! The check also reads the cluster's own current record. A cluster that is a
//! consumer there stays one until its platform removes it: a build that no
//! longer loads the interface file would otherwise be held to nothing.
//!
//! When the record says that the build is outside the grant, the check
//! refuses. When no record says what the grant is, the check returns
//! [`Unchecked`] for the caller to show, and the deploy goes on.

use std::cmp::Ordering;
use std::collections::BTreeMap;

use kube::api::DynamicObject;
use kube::client::Client;
use serde::Deserialize;
use serde_json::Value;
use thiserror::Error;

use super::activation::{self, PinnedInterface, Record, RecordsError};
use super::errors::api_error;
use crate::eval::store_graph::StoreGraph;
use crate::manifest::diff::equivalence::compare_quantities;
use crate::manifest::keys::{ACTIVATIONS_CRD, CONSUMER_LABEL};
use crate::manifest::kinds::GroupKind;
use crate::manifest::lifecycle::{is_kix_internal_kind, made_by};
use crate::manifest::types::{CLUSTER_SCOPED, ResourceId};

/// How many objects a refusal names for one reason before it counts the rest.
const LISTED: usize = 10;

/// The Namespace label that sets the Pod Security level Kubernetes enforces.
const POD_SECURITY_ENFORCE: &str = "pod-security.kubernetes.io/enforce";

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
#[serde(rename_all = "camelCase")]
struct NamespaceGrant {
    /// The most namespaces a build may make under the pattern.
    max: Option<usize>,
    /// The loosest Pod Security level a namespace may have. `None` when the
    /// platform sets none, or an older library built it.
    pod_security: Option<PodSecurity>,
    /// The most each namespace's quota may allow, by ResourceQuota key.
    #[serde(default)]
    quota: BTreeMap<String, Value>,
    /// The `spec.limits` entries of each namespace's LimitRange. The
    /// [`RANGE_BOUNDS`] hold a build to their amounts, and a default only to
    /// having one.
    #[serde(default)]
    limit_range: Vec<Value>,
}

/// The fields of a LimitRange entry that bound a pod, each with whether it is
/// a minimum. A quota on limits needs the minimum too: a limit of `0` means no
/// limit, and the quota counts it as 0.
const RANGE_BOUNDS: &[(&str, bool)] = &[
    ("min", true),
    ("max", false),
    ("maxLimitRequestRatio", false),
];

/// Return what `built`, the LimitRange entries of a namespace, lacks of the
/// bounds in the entry `granted`.
fn range_problems(granted: &Value, built: &[Value]) -> Vec<String> {
    let kind = &granted["type"];
    let mut wrong = Vec::new();
    for (field, is_min) in RANGE_BOUNDS {
        for (resource, bound) in read::<Value>(granted, &format!("/{field}")) {
            let holds = built.iter().any(|entry| {
                entry["type"] == *kind
                    && entry[field].get(&resource).is_some_and(|set| {
                        if *is_min {
                            at_most(&bound, set)
                        } else {
                            at_most(set, &bound)
                        }
                    })
            });
            if !holds {
                wrong.push(format!(
                    "the LimitRange sets no `{field}` of {} {} for {resource} on type {}",
                    plain(&bound),
                    if *is_min { "or more" } else { "or less" },
                    plain(kind),
                ));
            }
        }
    }
    // Any default closes the gap, so its amount is the consumer's to choose.
    // Kubernetes does not require a limit of each container in a pod with
    // `spec.resources`, so without a default, or a maximum, which gives one,
    // such a pod runs without a limit and the quota counts nothing.
    for resource in read::<Value>(granted, "/default").keys() {
        let holds = built.iter().any(|entry| {
            entry["type"] == *kind
                && ["default", "max"]
                    .iter()
                    .any(|field| entry[field].get(resource).is_some())
        });
        if !holds {
            wrong.push(format!(
                "the LimitRange sets no `default` for {resource} on type {}",
                plain(kind)
            ));
        }
    }
    wrong
}

/// A Pod Security level, ordered from the loosest to the strictest.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Deserialize)]
#[serde(rename_all = "lowercase")]
enum PodSecurity {
    Privileged,
    Baseline,
    Restricted,
}

impl std::fmt::Display for PodSecurity {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            PodSecurity::Privileged => "privileged",
            PodSecurity::Baseline => "baseline",
            PodSecurity::Restricted => "restricted",
        })
    }
}

/// What a build sets on one namespace.
#[derive(Debug, Clone, Default)]
struct BuiltNamespace {
    /// The labels of its Namespace, or `None` when the build makes objects in
    /// the namespace and not the Namespace itself.
    labels: Option<BTreeMap<String, String>>,
    /// The limits of each ResourceQuota that counts every pod. One with a
    /// scope counts some of them, so it does not hold the namespace to
    /// anything.
    quotas: Vec<BTreeMap<String, Value>>,
    /// The `spec.limits` entries of its LimitRanges.
    limit_range: Vec<Value>,
}

impl BuiltNamespace {
    /// Return what a build of `manifests` sets on each namespace it makes or
    /// puts objects in. Kix's own records run no pods, so they do not count.
    fn all(manifests: &[&Value]) -> BTreeMap<String, BuiltNamespace> {
        let mut all: BTreeMap<String, BuiltNamespace> = BTreeMap::new();
        let manifests: Vec<&Value> = manifests
            .iter()
            .copied()
            .filter(|m| !is_kix_internal_kind(GroupKind::of_manifest(m)))
            .collect();
        for object in made_by(manifests.iter().copied()) {
            if is_namespace(&object) {
                all.entry(object.name).or_default();
            } else if object.namespace != CLUSTER_SCOPED {
                all.entry(object.namespace).or_default();
            }
        }
        for manifest in manifests {
            let id = ResourceId::from_value(manifest);
            if is_namespace(&id) {
                if let Some(built) = all.get_mut(&id.name) {
                    built.labels = Some(read(manifest, "/metadata/labels"));
                }
            } else if id.group.is_empty() && id.kind == "LimitRange" {
                if let Some(built) = all.get_mut(&id.namespace)
                    && let Some(entries) = manifest["spec"]["limits"].as_array()
                {
                    built.limit_range.extend(entries.iter().cloned());
                }
            } else if id.group.is_empty()
                && id.kind == "ResourceQuota"
                && let Some(built) = all.get_mut(&id.namespace)
                && ["scopes", "scopeSelector"]
                    .iter()
                    .all(|field| manifest["spec"][field].is_null())
            {
                built.quotas.push(read(manifest, "/spec/hard"));
            }
        }
        all
    }

    /// Return the Pod Security level Kubernetes enforces in the namespace.
    /// One without the label, or with a value Kubernetes does not know, gets
    /// no more than `privileged`.
    fn level(&self) -> PodSecurity {
        self.labels
            .as_ref()
            .and_then(|labels| labels.get(POD_SECURITY_ENFORCE))
            .and_then(|level| serde_json::from_value(Value::String(level.clone())).ok())
            .unwrap_or(PodSecurity::Privileged)
    }
}

/// Read the map at `pointer` of `manifest`, empty when it has none.
fn read<T: serde::de::DeserializeOwned>(manifest: &Value, pointer: &str) -> BTreeMap<String, T> {
    manifest
        .pointer(pointer)
        .and_then(|map| serde_json::from_value(map.clone()).ok())
        .unwrap_or_default()
}

/// Return whether quantity `amount` is no more than `most`. Text that is no
/// quantity is no more than itself only.
fn at_most(amount: &Value, most: &Value) -> bool {
    amount == most
        || matches!(
            compare_quantities(amount, most),
            Some(Ordering::Less | Ordering::Equal)
        )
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
    /// Return the settings of `namespace`: those of its exact name, which the
    /// library merged with those of the pattern that matches it, or else
    /// those of the pattern.
    fn settings_of(&self, namespace: &str) -> Option<&NamespaceGrant> {
        self.namespaces.get(namespace).or_else(|| {
            self.namespaces
                .iter()
                .find(|(pattern, _)| matches(pattern, namespace))
                .map(|(_, settings)| settings)
        })
    }

    /// Return one line for each setting of the platform that a granted
    /// namespace of `build` does not have.
    fn loose(&self, build: &ConsumerBuild) -> Vec<String> {
        let ConsumerBuild {
            cluster,
            platform,
            consumer,
            ..
        } = build;
        build
            .namespaces
            .iter()
            .filter(|(name, _)| self.refuses_namespace(name, build).is_none())
            .filter_map(|(name, built)| Some((name, built, self.settings_of(name)?)))
            .flat_map(|(name, built, granted)| {
                let level = granted.pod_security.unwrap_or(PodSecurity::Privileged);
                let Some(labels) = &built.labels else {
                    let sets_any = level > PodSecurity::Privileged
                        || !granted.quota.is_empty()
                        || !granted.limit_range.is_empty();
                    let make = if build.rollback {
                        String::new()
                    } else {
                        format!(". Add `namespaces.{name} = {{ }};` to '{cluster}', so that Kix makes it with these settings")
                    };
                    return sets_any
                        .then(|| format!("namespace {name}: the build does not make the Namespace{make}"))
                        .into_iter()
                        .collect();
                };
                let mut wrong = Vec::new();
                if labels.get(CONSUMER_LABEL) != Some(consumer) {
                    wrong.push(format!(
                        "the label `{CONSUMER_LABEL}` is not '{consumer}'. If a package makes this Namespace, a new interface file does not help: stop the package making it, and add `namespaces.{name} = {{ }};` to '{cluster}'"
                    ));
                }
                if built.level() < level {
                    let set = match labels.get(POD_SECURITY_ENFORCE) {
                        Some(set) => format!("the Pod Security level is {set}"),
                        None => "no Pod Security level is set".to_string(),
                    };
                    wrong.push(format!("{set}, and '{platform}' requires {level}"));
                }
                for (key, most) in &granted.quota {
                    let amounts: Vec<&Value> =
                        built.quotas.iter().filter_map(|q| q.get(key)).collect();
                    if amounts.iter().any(|amount| at_most(amount, most)) {
                        continue;
                    }
                    let set = match amounts.first() {
                        Some(amount) => format!("the quota allows {} of {key}", plain(amount)),
                        None => format!("the quota does not set `{key}`"),
                    };
                    wrong.push(format!("{set}, and '{platform}' allows {}", plain(most)));
                }
                for entry in &granted.limit_range {
                    wrong.extend(range_problems(entry, &built.limit_range));
                }
                wrong
                    .iter()
                    .map(|why| format!("namespace {name}: {why}"))
                    .collect::<Vec<_>>()
            })
            .collect()
    }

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

/// Return `value` as a message shows it, without quotes around text.
fn plain(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        other => other.to_string(),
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
    /// What the build sets on each namespace it makes or uses.
    namespaces: BTreeMap<String, BuiltNamespace>,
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
            consumer: pinned.consumer.clone(),
            interface: interface_file(&pinned),
            rollback: false,
            objects,
            namespaces: BuiltNamespace::all(
                &graph
                    .resources
                    .values()
                    .map(|r| &r.manifest)
                    .collect::<Vec<_>>(),
            ),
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

    /// Return the definition to change after a refusal, in words.
    fn version(&self) -> String {
        if self.rollback {
            format!("the version of '{}' that you roll back to", self.cluster)
        } else {
            format!("'{}'", self.cluster)
        }
    }
}

/// Return the interface file a build loads as a message names it.
fn interface_file(pinned: &PinnedInterface) -> String {
    match &pinned.path {
        Some(path) => format!("the interface file (`{path}`)"),
        None => "the interface file".to_string(),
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
    /// The build makes objects the platform does not grant, or its namespaces
    /// do not hold their pods to what the platform sets.
    #[error("{}", outside(.build, .problems, .loose))]
    Outside {
        build: Box<ConsumerBuild>,
        /// One line for each reason an object is not granted.
        problems: Vec<String>,
        /// One line for each setting of the platform a namespace lacks.
        loose: Vec<String>,
    },
    /// The cluster is a consumer of the platform now, and the build is not
    /// that consumer's.
    #[error("{}", leaving(.cluster, .platform, .pinned))]
    Leaving {
        cluster: String,
        platform: String,
        pinned: PinnedInterface,
    },
    /// The platform's live deploy does not have this consumer.
    #[error(
        "[K8306] platform '{platform}' has no consumer '{consumer}' in its live deploy, and cluster '{cluster}' was built as that consumer\n  \
         Nothing was applied to the cluster.\n\n  \
         Next:\n    \
         Ask the team that runs '{platform}' whether consumer '{consumer}' was renamed, was removed, or is not deployed yet.\n    \
         - Renamed: in {version}, replace {interface} with the file that '{platform}' writes for the new name. Then deploy it with `kix deploy {cluster}`.\n    \
         - Removed: in {version}, remove `kix.interface` for '{platform}'. Then deploy it with `kix deploy {cluster}`.\n    \
         - Not deployed yet: run this command again once the live deploy of '{platform}' has consumer '{consumer}'."
    )]
    NotAConsumer {
        cluster: String,
        platform: String,
        consumer: String,
        interface: String,
        /// The definition to change, in words.
        version: String,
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
        "could not read the deployment records of '{records_of}' to check what cluster '{cluster}' may deploy\n  \
         Nothing was applied to the cluster.\n\n  \
         Kubernetes API error:\n    {}\n\n  \
         Next:\n    \
         Try again. If it fails again, check the credentials, and that the API server is reachable.",
        api_error(&.source.source)
    )]
    Read {
        cluster: String,
        /// The Kix cluster whose records could not be read: the cluster
        /// itself or its platform.
        records_of: String,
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

/// Return `lines` as a message lists them.
fn bullets(lines: &[String]) -> String {
    let lines: Vec<String> = lines.iter().map(|p| format!("    - {p}")).collect();
    lines.join("\n")
}

/// Return the message of [`GrantError::Outside`].
fn outside(build: &ConsumerBuild, problems: &[String], loose: &[String]) -> String {
    let ConsumerBuild {
        cluster,
        platform,
        consumer,
        interface,
        rollback,
        ..
    } = build;
    let version = build.version();
    let mut text = format!(
        "[K8306] this build of '{cluster}' is outside what platform '{platform}' grants it\n  \
         Nothing was applied to the cluster."
    );
    if !problems.is_empty() {
        let leave_out = if *rollback {
            format!("remove them from {version}, and deploy that with `kix deploy {cluster}`")
        } else {
            format!(
                "replace {interface} with that of the live deploy of '{platform}', remove the objects from '{cluster}', and deploy it again"
            )
        };
        text += &format!(
            "\n\n  \
             Not granted:\n{}\n\n  \
             Why:\n    \
             Kix checked the build against its own copy of {interface}. That copy does not match the live deploy of '{platform}'.\n\n  \
             Next (choose one):\n    \
             - To keep these objects, ask the team that runs '{platform}' whether consumer '{consumer}' may have them. Once the live deploy of '{platform}' grants them, run this command again.\n    \
             - To leave them out, {leave_out}.",
            bullets(problems)
        );
    }
    if !loose.is_empty() {
        let take = if *rollback {
            format!(
                "in {version}, replace {interface} with that of the live deploy of '{platform}'. Then deploy it with `kix deploy {cluster}`."
            )
        } else {
            format!(
                "ask the team that runs it for the interface file of its live deploy. Replace {interface} with it, and deploy '{cluster}' again. These settings come from that file, whatever '{cluster}' sets itself."
            )
        };
        text += &format!(
            "\n\n  \
             Namespaces that do not have the settings '{platform}' requires:\n{}\n\n  \
             Next (choose one):\n    \
             - To take the settings that '{platform}' requires, {take}\n    \
             - To have other settings, ask the team that runs '{platform}' to change them for consumer '{consumer}'. Once '{platform}' is deployed with the change, run this command again.",
            bullets(loose)
        );
    }
    text
}

/// Return the message of [`GrantError::Leaving`].
fn leaving(cluster: &str, platform: &str, pinned: &PinnedInterface) -> String {
    let consumer = &pinned.consumer;
    let interface = interface_file(pinned);
    format!(
        "[K8306] cluster '{cluster}' is consumer '{consumer}' of platform '{platform}', and this build does not load the interface file for that consumer\n  \
         Nothing was applied to the cluster.\n\n  \
         Why:\n    \
         The live deploy of '{platform}' still has consumer '{consumer}'. Without that interface file, Kix cannot check this build against what '{platform}' grants '{consumer}'.\n\n  \
         Next (choose one):\n    \
         - To stay a consumer, deploy a build of '{cluster}' that loads {interface} of '{platform}' with `kix.interface`.\n    \
         - If '{cluster}' is no longer consumer '{consumer}', ask the team that runs '{platform}' to remove '{consumer}' and deploy '{platform}'. Then run this command again."
    )
}

/// Return the current record of Kix cluster `records_of`, read to check what
/// `cluster` may deploy. `Err(None)` says that the account may not read it.
async fn current(
    client: &Client,
    cluster: &str,
    records_of: &str,
) -> Result<Option<Record>, Option<GrantError>> {
    activation::read_current(client, records_of)
        .await
        .map_err(|e| {
            (!e.forbidden()).then(|| GrantError::Read {
                cluster: cluster.to_string(),
                records_of: records_of.to_string(),
                source: Box::new(e),
            })
        })
}

/// Refuse a build of `cluster` that drops the cluster's platform: the
/// cluster's current record says it is a consumer, the platform's still lists
/// that consumer, and `build` is not that consumer's. The first deploy of a
/// cluster has no record to compare with, so it passes.
async fn refuse_leaving(
    client: &Client,
    cluster: &str,
    build: Option<&ConsumerBuild>,
) -> Result<(), GrantError> {
    // An account that may not read the records cannot deploy with them
    // either, and the command says so when it opens them.
    let of = async |name: &str| match current(client, cluster, name).await {
        Ok(record) => Ok(record),
        Err(None) => Ok(None),
        Err(Some(e)) => Err(e),
    };
    let Some(own) = of(cluster).await? else {
        return Ok(());
    };
    for (platform, pinned) in own.interfaces {
        if build.is_some_and(|b| b.platform == platform && b.consumer == pinned.consumer) {
            continue;
        }
        if of(&platform)
            .await?
            .is_some_and(|p| p.published_interfaces.contains_key(&pinned.consumer))
        {
            return Err(GrantError::Leaving {
                cluster: cluster.to_string(),
                platform,
                pinned,
            });
        }
    }
    Ok(())
}

/// Refuse a build of Kix cluster `cluster` when it is outside what its
/// platform's current record on the cluster behind `client` grants, when that
/// record does not list the consumer, or when it drops the platform the
/// cluster is a consumer of. `build` is `None` for a build that loads no
/// interface file. Return [`Unchecked`] when nothing there says what the grant
/// is.
pub async fn check(
    client: &Client,
    cluster: &str,
    build: Option<&ConsumerBuild>,
) -> Result<Option<Unchecked>, GrantError> {
    refuse_leaving(client, cluster, build).await?;
    let Some(build) = build else {
        return Ok(None);
    };
    let ConsumerBuild {
        platform,
        consumer,
        interface,
        ..
    } = build;
    let unchecked = |why| {
        Ok(Some(Unchecked {
            cluster: cluster.to_string(),
            platform: platform.clone(),
            consumer: consumer.clone(),
            why,
        }))
    };
    let record = match current(client, cluster, platform).await {
        Ok(Some(record)) => record,
        Ok(None) => return unchecked(NoAnswer::NoLiveDeploy),
        Err(None) => return unchecked(NoAnswer::Forbidden),
        Err(Some(e)) => return Err(e),
    };
    if !record.has_build_spec {
        return unchecked(NoAnswer::NoGrant);
    }
    if !record.published_interfaces.contains_key(consumer) {
        return Err(GrantError::NotAConsumer {
            cluster: cluster.to_string(),
            platform: platform.clone(),
            consumer: consumer.clone(),
            interface: interface.clone(),
            version: build.version(),
        });
    }
    let Some(grant) = record.grants.get(consumer) else {
        return unchecked(NoAnswer::NoGrant);
    };
    let grant: Grant =
        serde_json::from_value(grant.clone()).map_err(|source| GrantError::Unreadable {
            cluster: cluster.to_string(),
            platform: platform.clone(),
            consumer: consumer.clone(),
            source,
        })?;
    let problems = grant.problems(build);
    let loose = grant.loose(build);
    if problems.is_empty() && loose.is_empty() {
        return Ok(None);
    }
    Err(GrantError::Outside {
        build: Box::new(build.clone()),
        problems,
        loose,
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
            namespaces: BTreeMap::new(),
        }
    }

    /// The build of `acme-prod` that makes `manifests`.
    fn build_of(manifests: &[Value]) -> ConsumerBuild {
        ConsumerBuild {
            namespaces: BuiltNamespace::all(&manifests.iter().collect::<Vec<_>>()),
            ..build(manifests.iter().map(ResourceId::from_value))
        }
    }

    /// The Namespace `acme-app` as the library makes it for consumer `acme`,
    /// with Pod Security level `level`.
    fn namespace(level: &str) -> Value {
        json!({
            "apiVersion": "v1",
            "kind": "Namespace",
            "metadata": { "name": "acme-app", "labels": {
                CONSUMER_LABEL: "acme",
                "pod-security.kubernetes.io/enforce": level,
            } },
        })
    }

    /// A ResourceQuota in `acme-app` with `spec`.
    fn quota(name: &str, spec: Value) -> Value {
        json!({
            "apiVersion": "v1",
            "kind": "ResourceQuota",
            "metadata": { "name": name, "namespace": "acme-app" },
            "spec": spec,
        })
    }

    /// A grant of `acme-*` with level `baseline` and `quota`.
    fn bounded(quota: Value) -> Value {
        json!({ "namespaces": { "acme-*": { "podSecurity": "baseline", "quota": quota } } })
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
        check(&FakeApi::new([record]).client(), "acme-prod", Some(build)).await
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
            text.contains("remove them from the version of 'acme-prod' that you roll back to"),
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
        let text = err.to_string();
        assert!(text.contains("has no consumer 'acme'"), "{text}");
        assert!(
            text.contains("- Removed: in 'acme-prod', remove `kix.interface`"),
            "{text}"
        );

        let globex = json!({ "globex": { "interface": "/nix/store/x.json", "sha256": "aa" } });
        let err = checked(platform(globex), &build([]).rolled_back())
            .await
            .unwrap_err();
        let text = err.to_string();
        assert!(
            text.contains("- Removed: in the version of 'acme-prod' that you roll back to, remove `kix.interface`"),
            "{text}"
        );
    }

    /// Nothing on the cluster says what the grant is: the deploy goes on with
    /// a warning that says so.
    #[tokio::test]
    async fn a_grant_no_record_holds_is_a_warning() {
        let outside = build([core("ConfigMap", "other-team", "web")]);
        let warning = |checked: Option<Unchecked>| checked.expect("a warning").to_string();

        let none = check(&FakeApi::new([]).client(), "acme-prod", Some(&outside))
            .await
            .unwrap();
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
        api.fail_next(&records_path(), 2, 403);
        let text = warning(
            check(&api.client(), "acme-prod", Some(&outside))
                .await
                .unwrap(),
        );
        assert!(text.contains("403 Forbidden"), "{text}");
    }

    /// A read that fails for another reason stops the deploy: the platform
    /// may well refuse the build.
    #[tokio::test]
    async fn an_unread_record_stops_the_deploy() {
        let api = FakeApi::new([platform(granting(acme_apps()))]);
        api.fail_next(&records_path(), 20, 500);
        let err = check(&api.client(), "acme-prod", Some(&build([])))
            .await
            .unwrap_err();
        assert!(err.is_unread(), "{err}");
    }

    /// A namespace may be stricter than the platform asks, never looser.
    #[tokio::test]
    async fn a_looser_pod_security_level_is_refused() {
        let grant = || bounded(json!({}));
        for level in ["baseline", "restricted"] {
            let build = build_of(&[namespace(level)]);
            assert_eq!(
                checked(platform(granting(grant())), &build).await.unwrap(),
                None,
                "{level}"
            );
        }
        let text = refusal(grant(), &build_of(&[namespace("privileged")])).await;
        assert!(
            text.contains(
                "- namespace acme-app: the Pod Security level is privileged, and 'prod' requires baseline\n"
            ),
            "{text}"
        );
        assert!(!text.contains("Not granted"), "{text}");
        assert!(
            text.contains("Replace the interface file (`kix-interface/prod.json`) with it, and deploy 'acme-prod' again."),
            "{text}"
        );

        let mut unset = namespace("baseline");
        unset["metadata"]["labels"]
            .as_object_mut()
            .unwrap()
            .remove(POD_SECURITY_ENFORCE);
        let text = refusal(grant(), &build_of(&[unset]).rolled_back()).await;
        assert!(
            text.contains(
                "- namespace acme-app: no Pod Security level is set, and 'prod' requires baseline\n"
            ),
            "{text}"
        );
        assert!(
            text.contains("in the version of 'acme-prod' that you roll back to"),
            "{text}"
        );
    }

    /// The quota is compared by amount, so another spelling of the same
    /// amount passes.
    #[tokio::test]
    async fn a_quota_above_the_grant_is_refused() {
        let grant = || bounded(json!({ "requests.cpu": "1", "limits.memory": "1Gi" }));
        let with = |cpu: &str, memory: &str| {
            build_of(&[
                namespace("baseline"),
                quota(
                    "acme-app-quota",
                    json!({ "hard": { "requests.cpu": cpu, "limits.memory": memory, "pods": "9" } }),
                ),
            ])
        };
        for (cpu, memory) in [("1", "1Gi"), ("1000m", "1024Mi"), ("0.5", "1000Mi")] {
            assert_eq!(
                checked(platform(granting(grant())), &with(cpu, memory))
                    .await
                    .unwrap(),
                None,
                "{cpu} {memory}"
            );
        }
        let text = refusal(grant(), &with("1001m", "1025Mi")).await;
        assert!(
            text.contains(
                "- namespace acme-app: the quota allows 1025Mi of limits.memory, and 'prod' allows 1Gi\n    - namespace acme-app: the quota allows 1001m of requests.cpu, and 'prod' allows 1\n"
            ),
            "{text}"
        );
    }

    /// Every granted key needs a limit that counts all pods. Kubernetes holds
    /// a namespace to each of its quotas, so two may share the keys.
    #[tokio::test]
    async fn a_quota_that_is_missing_or_counts_some_pods_is_refused() {
        let grant = || bounded(json!({ "pods": "10", "limits.memory": "4Gi" }));
        let memory = json!({ "hard": { "limits.memory": "4Gi" } });
        let shared = build_of(&[
            namespace("baseline"),
            quota("memory", memory.clone()),
            quota("pods", json!({ "hard": { "pods": "10" } })),
        ]);
        assert_eq!(
            checked(platform(granting(grant())), &shared).await.unwrap(),
            None
        );
        for some in [
            json!({ "hard": { "pods": "10" }, "scopes": ["BestEffort"] }),
            json!({ "hard": { "pods": "10" }, "scopeSelector": { "matchExpressions": [
                { "scopeName": "PriorityClass", "operator": "Exists" }
            ] } }),
        ] {
            let build = build_of(&[
                namespace("baseline"),
                quota("memory", memory.clone()),
                quota("pods", some),
            ]);
            let text = refusal(grant(), &build).await;
            assert!(
                text.contains(
                    "- namespace acme-app: the quota does not set `pods`, and 'prod' allows 10\n"
                ),
                "{text}"
            );
        }
    }

    /// The minimum and maximum of the platform's LimitRange hold. A default
    /// may have another amount, or be the one a maximum gives, but Kubernetes
    /// must have one to give.
    #[tokio::test]
    async fn a_limit_range_without_the_granted_bounds_is_refused() {
        let grant = || {
            json!({ "namespaces": { "acme-*": { "limitRange": [{
                "type": "Container",
                "min": { "memory": "1Mi" },
                "max": { "memory": "1Gi" },
                "default": { "memory": "128Mi" },
            }] } } })
        };
        let with = |entry: Value| {
            build_of(&[
                namespace("baseline"),
                json!({
                    "apiVersion": "v1",
                    "kind": "LimitRange",
                    "metadata": { "name": "acme-app-limits", "namespace": "acme-app" },
                    "spec": { "limits": [entry] },
                }),
            ])
        };
        for inside in [
            json!({
                "type": "Container",
                "min": { "memory": "1024Ki" },
                "max": { "memory": "512Mi" },
                "default": { "memory": "256Mi" },
            }),
            json!({ "type": "Container", "min": { "memory": "1Mi" }, "max": { "memory": "1Gi" } }),
        ] {
            assert_eq!(
                checked(platform(granting(grant())), &with(inside))
                    .await
                    .unwrap(),
                None
            );
        }
        let min = "the LimitRange sets no `min` of 1Mi or more for memory on type Container";
        let max = "the LimitRange sets no `max` of 1Gi or less for memory on type Container";
        let default = "the LimitRange sets no `default` for memory on type Container";
        for (entry, wrong) in [
            (
                json!({ "type": "Container", "min": { "memory": "1Mi" } }),
                vec![max, default],
            ),
            (
                json!({ "type": "Container", "min": { "memory": "0" }, "max": { "memory": "2Gi" } }),
                vec![min, max],
            ),
            (
                json!({ "type": "Container", "max": { "memory": "1Gi" } }),
                vec![min],
            ),
            (
                json!({ "type": "Pod", "min": { "memory": "1Mi" }, "max": { "memory": "1Gi" } }),
                vec![min, max, default],
            ),
        ] {
            let text = refusal(grant(), &with(entry)).await;
            for why in [min, max, default] {
                let line = format!("- namespace acme-app: {why}\n");
                assert_eq!(text.contains(&line), wrong.contains(&why), "{why}: {text}");
            }
        }
    }

    /// The network policies of the platform let a consumer's namespaces in by
    /// this label, so another consumer's name would open that one's services.
    #[tokio::test]
    async fn a_namespace_labelled_for_another_consumer_is_refused() {
        let mut labelled = namespace("baseline");
        labelled["metadata"]["labels"][CONSUMER_LABEL] = json!("globex");
        let text = refusal(acme_apps(), &build_of(&[labelled])).await;
        assert!(
            text.contains(&format!(
                "- namespace acme-app: the label `{CONSUMER_LABEL}` is not 'acme'. If a package makes this Namespace,"
            )),
            "{text}"
        );
    }

    /// A build that puts objects in a namespace it does not make cannot say
    /// what the namespace holds its pods to.
    #[tokio::test]
    async fn a_namespace_the_build_does_not_make_is_refused() {
        let build = build_of(&[json!({
            "apiVersion": "v1",
            "kind": "ConfigMap",
            "metadata": { "name": "web", "namespace": "acme-app" },
        })]);
        let text = refusal(bounded(json!({})), &build).await;
        assert!(
            text.contains("Add `namespaces.acme-app = { };` to 'acme-prod'"),
            "{text}"
        );
        // A rollback applies a build that is already made.
        let text = refusal(bounded(json!({})), &build.clone().rolled_back()).await;
        assert!(!text.contains("Add `namespaces"), "{text}");
        // Kix's own records run no pods.
        let own = build_of(&[json!({
            "apiVersion": keys::API_VERSION,
            "kind": "PackageInstance",
            "metadata": { "name": "web", "namespace": "acme-app" },
        })]);
        assert!(own.namespaces.is_empty());
        // A platform that sets nothing on the namespace asks for nothing.
        assert_eq!(
            checked(platform(granting(acme_apps())), &build)
                .await
                .unwrap(),
            None
        );
    }

    /// The entry of an exact name holds its whole settings, so the pattern's
    /// do not count for it.
    #[tokio::test]
    async fn an_exact_name_has_its_own_settings() {
        let grant = json!({ "namespaces": {
            "acme-*": { "podSecurity": "restricted" },
            "acme-app": { "podSecurity": "baseline" },
        } });
        let build = build_of(&[namespace("baseline")]);
        assert_eq!(
            checked(platform(granting(grant)), &build).await.unwrap(),
            None
        );
    }

    /// The current record of `acme-prod`, deployed as consumer `acme` of
    /// `prod`.
    fn own_record() -> Value {
        json!({
            "apiVersion": keys::API_VERSION,
            "kind": "Activation",
            "metadata": {
                "name": "acme-prod-1",
                "labels": {
                    "app.kubernetes.io/managed-by": "kix",
                    keys::CLUSTER_LABEL: "acme-prod",
                },
            },
            "spec": { "instances": {}, "interfaces": {
                "prod": { "consumer": "acme", "path": COPY, "sha256": "aa" }
            } },
            "status": { "phase": PHASE_ACTIVE },
        })
    }

    /// A consumer that drops the interface file, or loads that of another
    /// consumer, is refused for as long as its platform lists it.
    #[tokio::test]
    async fn a_consumer_leaves_only_once_its_platform_removed_it() {
        let globex = ConsumerBuild {
            consumer: "globex".into(),
            ..build([])
        };
        let listed = FakeApi::new([own_record(), platform(granting(acme_apps()))]);
        for other in [None, Some(&globex)] {
            let err = check(&listed.client(), "acme-prod", other)
                .await
                .unwrap_err();
            assert!(matches!(err, GrantError::Leaving { .. }), "{err}");
            assert!(!err.is_unread());
            assert!(err.to_string().contains(COPY), "{err}");
        }
        // Another cluster that is no consumer is not held to anything.
        assert_eq!(check(&listed.client(), "other", None).await.unwrap(), None);

        let removed = FakeApi::new([own_record(), platform(json!({}))]);
        assert_eq!(
            check(&removed.client(), "acme-prod", None).await.unwrap(),
            None
        );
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
