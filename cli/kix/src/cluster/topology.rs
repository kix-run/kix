//! Preflight check verifying that cluster nodes carry the topology labels
//! referenced by the plan's placement rules.
//!
//! The compiler derives `topologySpreadConstraints` from the cluster's zone
//! and host labels (`kix/lib/plugins/availability/module.nix`) without
//! inspecting live nodes. Under `DoNotSchedule`, a node without the label is not
//! a domain and cannot host the pod. On a cluster with custom node labels, a
//! wrong `cluster.topology.zoneKey` leaves every replica Pending. Without this
//! check, the first sign is a readiness stall naming only the Deployment.
//! Listing nodes once before apply reports the missing label and the affected
//! nodes directly.
//!
//! [`topology_keys`] extracts keys from the manifests, [`list_nodes`] fetches
//! node labels from the cluster, [`assess`] compares them, and [`Finding`]
//! formats each mismatch.
//!
//! A hard spread also caps how many replicas each node or zone may hold, so
//! [`assess_replica_fit`] compares each workload's replica count with the
//! nodes it can use, and [`ReplicaOverflow`] formats each workload that does
//! not fit.
//!
//! Pods that already share a node or zone beyond that cap, and keep data on
//! their node, stop the first rollout under it. [`list_live_pods`] reads the
//! running pods and their volumes, [`assess_shared_domains`] finds them, and
//! [`SharedDomain`] says what to move before the deploy.

use std::collections::{BTreeMap, BTreeSet};

use k8s_openapi::api::core::v1::{
    Node, PersistentVolume, PersistentVolumeClaim, PersistentVolumeSpec, Pod, Taint,
};
use kube::{Api, Client, api::ListParams};
use serde_json::Value;

use super::errors::{FailureClass, classify};
use crate::manifest::kinds::{self, GroupKind};
use crate::manifest::workload::pod_spec;

/// Which workloads name a topology key, split by how hard the rule is.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct KeyUse {
    /// Workloads using `DoNotSchedule` spread or `requiredDuringScheduling`
    /// affinity/anti-affinity, where a node without the label cannot run the pod.
    pub hard: BTreeSet<String>,
    /// Workloads using `ScheduleAnyway` spread or preferred
    /// affinity/anti-affinity, where a node without the label is simply ignored.
    pub soft: BTreeSet<String>,
}

/// The labels of one node and what keeps pods off it.
#[derive(Debug, Clone, PartialEq)]
pub struct NodeLabels {
    pub name: String,
    pub labels: BTreeMap<String, String>,
    /// True when the node is cordoned.
    pub unschedulable: bool,
    pub taints: Vec<Taint>,
}

impl NodeLabels {
    /// Return false when the node is cordoned or carries a `NoSchedule` or
    /// `NoExecute` taint. Such a node is excluded by `nodeTaintsPolicy:
    /// Honor` and by the scheduler alike, so its labels do not matter.
    pub fn placeable(&self) -> bool {
        !self.unschedulable && !self.taints.iter().any(keeps_pods_off)
    }
}

fn keeps_pods_off(taint: &Taint) -> bool {
    taint.effect == "NoSchedule" || taint.effect == "NoExecute"
}

/// Result of listing cluster nodes for the topology preflight check.
#[derive(Debug)]
pub enum NodesOutcome {
    Listed(Vec<NodeLabels>),
    /// The caller's service account may not list nodes, so the preflight check
    /// is skipped.
    Forbidden,
}

/// One topology label that some placeable node lacks.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Finding {
    pub key: String,
    /// Placeable nodes without the label, by name.
    pub missing: Vec<String>,
    /// How many placeable nodes there are in total.
    pub placeable: usize,
    /// The workloads whose hard rules name the key. Empty when only soft
    /// rules do.
    pub hard: BTreeSet<String>,
    pub soft: BTreeSet<String>,
}

impl Finding {
    /// Return whether the finding prevents pods from scheduling.
    pub fn is_warning(&self) -> bool {
        !self.hard.is_empty()
    }

    fn workloads(&self) -> String {
        let set = if self.hard.is_empty() {
            &self.soft
        } else {
            &self.hard
        };
        let mut names: Vec<&str> = set.iter().map(String::as_str).collect();
        let extra = names.len().saturating_sub(3);
        names.truncate(3);
        let mut s = names.join(", ");
        if extra > 0 {
            s.push_str(&format!(" and {extra} more"));
        }
        s
    }

    /// Format a one-line summary naming the label, the affected nodes, and the
    /// scheduling effect.
    pub fn describe(&self) -> String {
        let all = self.missing.len() == self.placeable;
        let where_ = if all {
            format!(
                "none of the {} schedulable node{} carries the label {}",
                self.placeable,
                if self.placeable == 1 { "" } else { "s" },
                self.key
            )
        } else {
            format!(
                "{} of {} schedulable nodes lack the label {} ({})",
                self.missing.len(),
                self.placeable,
                self.key,
                self.missing.join(", ")
            )
        };
        if self.hard.is_empty() {
            format!(
                "{where_}, so the best-effort spread of {} on it has no effect",
                self.workloads()
            )
        } else if all {
            format!(
                "{where_}, and {} must spread on it: every replica would stay Pending. \
                 Check cluster.topology.zoneKey and hostKey against the node labels",
                self.workloads()
            )
        } else {
            format!(
                "{where_}, and {} must spread on it: those nodes cannot take its pods",
                self.workloads()
            )
        }
    }
}

/// Extract every topology key referenced by pod placement rules in
/// `manifests`, grouped by workload and strictness. Inspects every kind with a
/// pod template (`manifest::workload::pod_spec`).
pub fn topology_keys(manifests: &[Value]) -> BTreeMap<String, KeyUse> {
    let mut keys: BTreeMap<String, KeyUse> = BTreeMap::new();
    for m in manifests {
        let Some(pod) = pod_spec(m) else { continue };
        let who = workload_name(m);
        let mut record = |key: Option<&Value>, hard: bool| {
            if let Some(k) = key.and_then(Value::as_str)
                && !k.is_empty()
            {
                let entry = keys.entry(k.to_string()).or_default();
                if hard {
                    entry.hard.insert(who.clone());
                } else {
                    entry.soft.insert(who.clone());
                }
            }
        };
        for c in pod
            .pointer("/topologySpreadConstraints")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            let hard = c.get("whenUnsatisfiable").and_then(Value::as_str) == Some("DoNotSchedule");
            record(c.get("topologyKey"), hard);
        }
        for side in ["podAntiAffinity", "podAffinity"] {
            let base = format!("/affinity/{side}");
            for term in pod
                .pointer(&format!(
                    "{base}/requiredDuringSchedulingIgnoredDuringExecution"
                ))
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
            {
                record(term.get("topologyKey"), true);
            }
            for weighted in pod
                .pointer(&format!(
                    "{base}/preferredDuringSchedulingIgnoredDuringExecution"
                ))
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
            {
                record(weighted.pointer("/podAffinityTerm/topologyKey"), false);
            }
        }
    }
    keys
}

fn workload_name(m: &Value) -> String {
    let kind = m.get("kind").and_then(Value::as_str).unwrap_or("?");
    let name = m
        .pointer("/metadata/name")
        .and_then(Value::as_str)
        .unwrap_or("?");
    match m.pointer("/metadata/namespace").and_then(Value::as_str) {
        Some(ns) => format!("{kind}/{name}@{ns}"),
        None => format!("{kind}/{name}"),
    }
}

/// List the nodes and reduce each to its name, placeability, and labels.
pub async fn list_nodes(client: &Client) -> Result<NodesOutcome, kube::Error> {
    let api: Api<Node> = Api::all(client.clone());
    match api.list(&ListParams::default()).await {
        Ok(list) => Ok(NodesOutcome::Listed(
            list.items.iter().map(node_labels).collect(),
        )),
        Err(e) if classify(&e) == FailureClass::Forbidden => Ok(NodesOutcome::Forbidden),
        Err(e) => Err(e),
    }
}

fn node_labels(node: &Node) -> NodeLabels {
    let spec = node.spec.as_ref();
    NodeLabels {
        name: node.metadata.name.clone().unwrap_or_default(),
        labels: node
            .metadata
            .labels
            .clone()
            .unwrap_or_default()
            .into_iter()
            .collect(),
        unschedulable: spec.and_then(|s| s.unschedulable).unwrap_or(false),
        taints: spec.and_then(|s| s.taints.clone()).unwrap_or_default(),
    }
}

/// Compare the keys the plan names with the labels the placeable nodes
/// carry. A soft-only key is reported only when no node carries it, since
/// a partial soft spread still does what it can.
pub fn assess(keys: &BTreeMap<String, KeyUse>, nodes: &[NodeLabels]) -> Vec<Finding> {
    let placeable: Vec<&NodeLabels> = nodes.iter().filter(|n| n.placeable()).collect();
    if placeable.is_empty() {
        return Vec::new();
    }
    keys.iter()
        .filter_map(|(key, use_)| {
            let missing: Vec<String> = placeable
                .iter()
                .filter(|n| !n.labels.contains_key(key))
                .map(|n| n.name.clone())
                .collect();
            if missing.is_empty() || (use_.hard.is_empty() && missing.len() < placeable.len()) {
                return None;
            }
            Some(Finding {
                key: key.clone(),
                missing,
                placeable: placeable.len(),
                hard: use_.hard.clone(),
                soft: use_.soft.clone(),
            })
        })
        .collect()
}

/// A workload with more replicas than its hard spread lets the nodes it can
/// use hold.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReplicaOverflow {
    pub workload: String,
    pub replicas: u64,
    pub key: String,
    /// The constraint's `maxSkew`.
    pub max_skew: u64,
    /// How many distinct values of `key` the nodes the workload can use carry.
    pub domains: u64,
    /// True when the constraint's `minDomains` exceeds `domains`. The
    /// scheduler then takes the smallest domain as empty, so `maxSkew` caps
    /// the replicas in each domain and the rest stay Pending. Otherwise the
    /// extra replicas share a domain.
    pub enforced: bool,
    /// A second enforced limit, on each node, when `key` is a zone key. The
    /// two together hold fewer replicas than either alone.
    pub host: Option<HostLimit>,
    /// The autoscaler whose maximum `replicas` is, as `Kind/name`, when the
    /// workload leaves `spec.replicas` to it.
    pub autoscaler: Option<String>,
}

/// The per-node limit that [`ReplicaOverflow`] combines with a per-zone one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostLimit {
    pub key: String,
    pub max_skew: u64,
    /// How many usable nodes the zones hold between them.
    pub nodes: u64,
    /// The replicas both limits let the usable nodes hold: for each zone,
    /// the smaller of the zone's limit and the node limit times its nodes.
    pub capacity: u64,
}

impl ReplicaOverflow {
    /// Say how many replicas the workload may run: its `spec.replicas`, or
    /// its autoscaler's maximum.
    fn requests(&self) -> String {
        match &self.autoscaler {
            Some(scaler) => format!(
                "{} may scale to {} replicas (the maximum of {scaler})",
                self.workload, self.replicas
            ),
            None => format!("{} requests {} replicas", self.workload, self.replicas),
        }
    }

    fn capacity(&self) -> u64 {
        match &self.host {
            Some(host) => host.capacity,
            None => self.max_skew * self.domains,
        }
    }

    /// Format a one-line summary naming the workload, the limit for each
    /// domain, and how many replicas cannot be placed.
    pub fn describe(&self) -> String {
        let (one, many, on) = domain_noun(&self.key);
        let pending = self.replicas - self.capacity();
        if let Some(host) = &self.host {
            let (node_one, node_many, _) = domain_noun(&host.key);
            let domains = if self.domains == 1 { one } else { many };
            let nodes = if host.nodes == 1 { node_one } else { node_many };
            return format!(
                "{}, but its DoNotSchedule spread allows at most {} per \
                 {one} ({}) and {} per {node_one} ({}). Across {} usable {domains} ({} usable \
                 {nodes}), at most {} can be scheduled, leaving {pending} Pending. Pending \
                 replicas count against its PodDisruptionBudget and can block node drains. This \
                 warning does not block deployment. Add {node_many} in {many} that lack \
                 capacity, lower the replica count, or set replicasPerDomain to allow more \
                 replicas per {one}.",
                self.requests(),
                self.max_skew,
                self.key,
                host.max_skew,
                host.key,
                self.domains,
                host.nodes,
                host.capacity,
            );
        }
        if self.enforced {
            let single = if one == "node" && self.domains == 1 {
                " On a single-node cluster, set `cluster.capabilities.multiNode = false;` so all \
                 replicas can run on that node."
            } else {
                ""
            };
            let domains = if self.domains == 1 { one } else { many };
            format!(
                "{}, but its DoNotSchedule spread allows at most {} per \
                 {one} ({}). Across {} usable {domains}, at most {} can be scheduled, leaving \
                 {pending} Pending. Pending replicas count against its PodDisruptionBudget and \
                 can block node drains. This warning does not block deployment. Add {many}, \
                 lower the replica count, or set replicasPerDomain to allow more replicas per \
                 {one}.{single}",
                self.requests(),
                self.max_skew,
                self.key,
                self.domains,
                self.capacity(),
            )
        } else {
            let domains = if self.domains == 1 { one } else { many };
            format!(
                "{} with a DoNotSchedule spread on {}, but its pods can use \
                 only {} {domains}, so more than {} will run {on} the same {one}. Because the \
                 constraint does not set minDomains above the {one} count, a node drain can also \
                 place an evicted replica {on} a surviving {one} alongside another replica, where \
                 it stays. Kix does not block the deploy. Add {many}, lower the replica count, or \
                 remove custom topologySpreadConstraints so Kix derives spread from the \
                 availability level.",
                self.requests(),
                self.key,
                self.domains,
                self.max_skew,
            )
        }
    }
}

const HOSTNAME_KEY: &str = "kubernetes.io/hostname";
const ZONE_KEY: &str = "topology.kubernetes.io/zone";

/// Return the singular and plural noun for the domains of `key`, and the
/// preposition a replica takes with them.
fn domain_noun(key: &str) -> (&'static str, &'static str, &'static str) {
    match key {
        HOSTNAME_KEY => ("node", "nodes", "on"),
        ZONE_KEY => ("zone", "zones", "in"),
        _ => ("domain", "domains", "in"),
    }
}

/// Return the refusal `kix deploy` prints when cluster `cluster` leaves
/// `cluster.capabilities.multiNode` unset (`multi_node_unset`) and the
/// Kubernetes cluster has one node that ordinary pods can run on, or `None`
/// otherwise. The build then assumes several nodes and keeps the replicas
/// of each set on separate nodes, so on one node every set of two or more
/// runs one pod and the rest wait Pending until the deploy times out.
///
/// A node counts unless a `NoSchedule` or `NoExecute` taint keeps pods
/// without tolerations off it, such as a control-plane taint. A cordon and
/// the `node.kubernetes.io/` taints do not rule a node out, as in
/// [`assess_replica_fit`]: a cordoned one-node cluster still has one node.
pub fn single_node_refusal(
    cluster: &str,
    multi_node_unset: bool,
    nodes: &[NodeLabels],
) -> Option<String> {
    if !multi_node_unset {
        return None;
    }
    let usable: Vec<&NodeLabels> = nodes
        .iter()
        .filter(|n| tolerates_all(&[], &n.taints))
        .collect();
    let [node] = usable.as_slice() else {
        return None;
    };
    Some(format!(
        "[K0073] Cluster '{cluster}' leaves `cluster.capabilities.multiNode` unset, so Kix \
         assumes multiple nodes and places replicas on separate nodes. This Kubernetes cluster \
         has only one usable node ({}), so any multi-replica workload would schedule one pod \
         and leave the remaining replicas Pending. Kix did not apply any changes.\n  \
         Fix: on a single-node cluster, set `cluster.capabilities.multiNode = false;` in the \
         '{cluster}' cluster definition. If this cluster should have multiple nodes, add them \
         before deploying, or set `cluster.capabilities.multiNode = true;` to deploy anyway.",
        node.name
    ))
}

/// Find every Deployment and StatefulSet whose `DoNotSchedule` spread caps
/// each domain at `maxSkew` replicas, and whose replica count exceeds that
/// cap times the domains its nodes carry.
///
/// A node the pod's `nodeSelector`, required node affinity, or untolerated
/// `NoSchedule`/`NoExecute` taints rule out does not count. A cordon and the
/// `node.kubernetes.io/` taints (not ready, unreachable, resource pressure)
/// do not rule a node out. They are passing states, and the replica count
/// should fit the cluster as it normally stands.
pub fn assess_replica_fit(manifests: &[Value], nodes: &[NodeLabels]) -> Vec<ReplicaOverflow> {
    let mut found = Vec::new();
    for m in manifests {
        let kind = GroupKind::of_manifest(m);
        if kind != kinds::DEPLOYMENT && kind != kinds::STATEFUL_SET {
            continue;
        }
        // A workload without spec.replicas is scaled by an autoscaler. Its
        // count is not known before deploy, but the autoscaler's maximum is
        // what the nodes must hold.
        let (replicas, autoscaler) = match m.pointer("/spec/replicas").and_then(Value::as_u64) {
            Some(replicas) => (replicas, None),
            None => match autoscaler_max(manifests, m) {
                Some((max, scaler)) => (max, Some(scaler)),
                None => continue,
            },
        };
        if replicas < 2 {
            continue;
        }
        let Some(pod) = pod_spec(m) else { continue };
        // Kix does not read every node affinity rule. Skip the workload
        // rather than count the wrong nodes.
        let Some(rule) = NodeRule::of(pod) else {
            continue;
        };
        let tolerations: &[Value] = pod
            .get("tolerations")
            .and_then(Value::as_array)
            .map_or(&[], Vec::as_slice);
        let usable: Vec<&NodeLabels> = nodes
            .iter()
            .filter(|n| rule.admits(&n.labels) && tolerates_all(tolerations, &n.taints))
            .collect();
        let mut overflows = Vec::new();
        let mut enforced_limits: Vec<(&str, u64)> = Vec::new();
        for c in pod
            .get("topologySpreadConstraints")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            if c.get("whenUnsatisfiable").and_then(Value::as_str) != Some("DoNotSchedule")
                || selects_nothing(c)
            {
                continue;
            }
            let Some(key) = c.get("topologyKey").and_then(Value::as_str) else {
                continue;
            };
            let max_skew = c.get("maxSkew").and_then(Value::as_u64).unwrap_or(1);
            let domains = usable
                .iter()
                .filter_map(|n| n.labels.get(key))
                .collect::<BTreeSet<_>>()
                .len() as u64;
            let enforced = c
                .get("minDomains")
                .and_then(Value::as_u64)
                .is_some_and(|min| min > domains);
            if enforced && domains > 0 {
                enforced_limits.push((key, max_skew));
            }
            // With no domain at all, every replica stays Pending for a
            // reason other than the replica count. The label check reports
            // a key that no node carries.
            if domains == 0 || replicas <= max_skew * domains {
                continue;
            }
            overflows.push(ReplicaOverflow {
                workload: workload_name(m),
                replicas,
                key: key.to_string(),
                max_skew,
                domains,
                enforced,
                host: None,
                autoscaler: autoscaler.clone(),
            });
        }
        match combined_limit(&enforced_limits, &usable) {
            // The two limits together hold no more than either alone, so
            // one warning with the combined count says it all.
            Some((zone_key, zone_skew, host)) if replicas > host.capacity => {
                found.push(ReplicaOverflow {
                    workload: workload_name(m),
                    replicas,
                    key: zone_key.to_string(),
                    max_skew: zone_skew,
                    domains: usable
                        .iter()
                        .filter(|n| n.labels.contains_key(host.key.as_str()))
                        .filter_map(|n| n.labels.get(zone_key))
                        .collect::<BTreeSet<_>>()
                        .len() as u64,
                    enforced: true,
                    host: Some(host),
                    autoscaler,
                });
            }
            _ => found.extend(overflows),
        }
    }
    found
}

/// Return whether `object` is an autoscaler of the `kind` named `name` in
/// `namespace`: its `spec.scaleTargetRef` names that workload. KEDA reads a
/// reference without a kind as a Deployment.
pub(crate) fn scales(object: &Value, kind: &str, name: &str, namespace: Option<&str>) -> bool {
    let Some(target) = object.pointer("/spec/scaleTargetRef") else {
        return false;
    };
    target.get("name").and_then(Value::as_str) == Some(name)
        && target
            .get("kind")
            .and_then(Value::as_str)
            .unwrap_or("Deployment")
            == kind
        && object
            .pointer("/metadata/namespace")
            .and_then(Value::as_str)
            == namespace
}

/// Return the largest replica count an autoscaler in `manifests` may give
/// `workload`, with the autoscaler as `Kind/name`, or `None` when none
/// scales it or none states its maximum. An autoscaler is any object with
/// `spec.scaleTargetRef` in the workload's namespace that names it: a
/// HorizontalPodAutoscaler (`spec.maxReplicas`), a KEDA ScaledObject
/// (`spec.maxReplicaCount`), or a KEDA HTTPScaledObject
/// (`spec.replicas.max`).
fn autoscaler_max(manifests: &[Value], workload: &Value) -> Option<(u64, String)> {
    let kind = workload.get("kind").and_then(Value::as_str)?;
    let name = workload.pointer("/metadata/name").and_then(Value::as_str)?;
    let namespace = workload
        .pointer("/metadata/namespace")
        .and_then(Value::as_str);
    manifests.iter().find_map(|s| {
        if !scales(s, kind, name, namespace) {
            return None;
        }
        let max = [
            "/spec/maxReplicas",
            "/spec/maxReplicaCount",
            "/spec/replicas/max",
        ]
        .iter()
        .find_map(|p| s.pointer(p).and_then(Value::as_u64))?;
        let scaler = format!(
            "{}/{}",
            s.get("kind").and_then(Value::as_str).unwrap_or("?"),
            s.pointer("/metadata/name")
                .and_then(Value::as_str)
                .unwrap_or("?")
        );
        Some((max, scaler))
    })
}

/// Return true when a spread constraint's `labelSelector` is missing or
/// empty. The scheduler then counts no pods for it, so it limits nothing.
fn selects_nothing(c: &Value) -> bool {
    match c.get("labelSelector") {
        None | Some(Value::Null) => true,
        Some(selector) => {
            selector
                .get("matchLabels")
                .and_then(Value::as_object)
                .is_none_or(|m| m.is_empty())
                && selector
                    .get("matchExpressions")
                    .and_then(Value::as_array)
                    .is_none_or(|e| e.is_empty())
        }
    }
}

/// Return true when every node of `nodes` that carries `key` has its own
/// value of it, as a hostname label does.
fn names_each_node(key: &str, nodes: &[&NodeLabels]) -> bool {
    let values: Vec<&String> = nodes.iter().filter_map(|n| n.labels.get(key)).collect();
    values.len() > 1 && values.iter().collect::<BTreeSet<_>>().len() == values.len()
}

/// Combine an enforced per-zone limit with an enforced per-node limit from
/// `limits` (`(key, maxSkew)`). The node limit is the one on
/// `kubernetes.io/hostname`, or else on a label that names each node; any
/// other limit is the zone limit. Return the zone key, its `maxSkew`, and the
/// [`HostLimit`], or `None` when the workload does not have both.
fn combined_limit<'a>(
    limits: &[(&'a str, u64)],
    usable: &[&NodeLabels],
) -> Option<(&'a str, u64, HostLimit)> {
    let (host_key, host_skew) = limits
        .iter()
        .find(|(key, _)| *key == HOSTNAME_KEY)
        .or_else(|| limits.iter().find(|(key, _)| names_each_node(key, usable)))?;
    let (zone_key, zone_skew) = limits.iter().find(|(key, _)| key != host_key)?;
    let mut nodes_per_zone: BTreeMap<&String, u64> = BTreeMap::new();
    for n in usable.iter().filter(|n| n.labels.contains_key(*host_key)) {
        if let Some(zone) = n.labels.get(*zone_key) {
            *nodes_per_zone.entry(zone).or_default() += 1;
        }
    }
    Some((
        zone_key,
        *zone_skew,
        HostLimit {
            key: host_key.to_string(),
            max_skew: *host_skew,
            nodes: nodes_per_zone.values().sum(),
            capacity: nodes_per_zone
                .values()
                .map(|n| (*zone_skew).min(host_skew * n))
                .sum(),
        },
    ))
}

/// The nodes a pod's `nodeSelector` and required node affinity admit.
struct NodeRule {
    selector: BTreeMap<String, String>,
    /// The `nodeSelectorTerms`, any one of which admits a node, or `None`
    /// when the pod has no required node affinity.
    terms: Option<Vec<Vec<Requirement>>>,
}

struct Requirement {
    key: String,
    operator: Operator,
    values: Vec<String>,
}

enum Operator {
    In,
    NotIn,
    Exists,
    DoesNotExist,
}

impl NodeRule {
    /// Read the rule from a pod spec. Return `None` when a term uses
    /// `matchFields` or an operator other than `In`, `NotIn`, `Exists`, or
    /// `DoesNotExist`.
    fn of(pod: &Value) -> Option<NodeRule> {
        let selector = pod
            .get("nodeSelector")
            .and_then(Value::as_object)
            .map(|o| {
                o.iter()
                    .map(|(k, v)| (k.clone(), v.as_str().unwrap_or_default().to_string()))
                    .collect()
            })
            .unwrap_or_default();
        let terms = match pod.pointer(
            "/affinity/nodeAffinity/requiredDuringSchedulingIgnoredDuringExecution/nodeSelectorTerms",
        ) {
            None | Some(Value::Null) => None,
            Some(terms) => Some(
                terms
                    .as_array()?
                    .iter()
                    .map(term_requirements)
                    .collect::<Option<Vec<_>>>()?,
            ),
        };
        Some(NodeRule { selector, terms })
    }

    fn admits(&self, labels: &BTreeMap<String, String>) -> bool {
        self.selector.iter().all(|(k, v)| labels.get(k) == Some(v))
            && self.terms.as_ref().is_none_or(|terms| {
                // A term with no requirements admits no node.
                terms
                    .iter()
                    .any(|term| !term.is_empty() && term.iter().all(|r| r.admits(labels)))
            })
    }
}

fn term_requirements(term: &Value) -> Option<Vec<Requirement>> {
    if term
        .get("matchFields")
        .and_then(Value::as_array)
        .is_some_and(|f| !f.is_empty())
    {
        return None;
    }
    term.get("matchExpressions")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .map(|e| {
            let operator = match e.get("operator").and_then(Value::as_str)? {
                "In" => Operator::In,
                "NotIn" => Operator::NotIn,
                "Exists" => Operator::Exists,
                "DoesNotExist" => Operator::DoesNotExist,
                _ => return None,
            };
            Some(Requirement {
                key: e.get("key").and_then(Value::as_str)?.to_string(),
                operator,
                values: e
                    .get("values")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect(),
            })
        })
        .collect()
}

impl Requirement {
    fn admits(&self, labels: &BTreeMap<String, String>) -> bool {
        let value = labels.get(&self.key);
        match self.operator {
            Operator::In => value.is_some_and(|v| self.values.contains(v)),
            Operator::NotIn => value.is_none_or(|v| !self.values.contains(v)),
            Operator::Exists => value.is_some(),
            Operator::DoesNotExist => value.is_none(),
        }
    }
}

/// Return whether `tolerations` let a pod onto a node with `taints`, leaving
/// out the cordon and the other `node.kubernetes.io/` taints.
fn tolerates_all(tolerations: &[Value], taints: &[Taint]) -> bool {
    taints
        .iter()
        .filter(|t| keeps_pods_off(t) && !t.key.starts_with("node.kubernetes.io/"))
        .all(|t| tolerations.iter().any(|tol| tolerates(tol, t)))
}

fn tolerates(toleration: &Value, taint: &Taint) -> bool {
    let field = |name: &str| toleration.get(name).and_then(Value::as_str).unwrap_or("");
    let effect = field("effect");
    if !effect.is_empty() && effect != taint.effect {
        return false;
    }
    let key = field("key");
    match field("operator") {
        // An empty key with Exists tolerates every taint.
        "Exists" => key.is_empty() || key == taint.key,
        "" | "Equal" => key == taint.key && field("value") == taint.value.as_deref().unwrap_or(""),
        _ => false,
    }
}

/// A pod of the cluster that runs or waits Pending, as
/// [`assess_shared_domains`] reads it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LivePod {
    pub namespace: String,
    pub name: String,
    /// The node the pod runs on, or `None` while it waits Pending.
    pub node: Option<String>,
    pub labels: BTreeMap<String, String>,
    /// The PersistentVolumeClaims whose volume is bound to one node.
    pub node_bound_claims: Vec<BoundClaim>,
    /// The names of the pod's `hostPath` volumes.
    pub host_paths: Vec<String>,
}

/// A PersistentVolumeClaim whose PersistentVolume holds its pod to one
/// node: the volume is `local` or `hostPath`, or its required node affinity
/// pins a hostname.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BoundClaim {
    pub name: String,
    /// The node label and value the volume's node affinity pins, such as
    /// `("kubernetes.io/hostname", "w1")`, or `metadata.name` for a
    /// `matchFields` pin. `None` when the volume names no node.
    pub pinned_to: Option<(String, String)>,
}

impl LivePod {
    fn node_bound(&self) -> bool {
        !self.node_bound_claims.is_empty() || !self.host_paths.is_empty()
    }

    /// Return the node the pod runs on, or, while it waits Pending, the node
    /// one of its claims' volumes pins it to.
    fn node_in<'a>(&'a self, nodes: &'a [NodeLabels]) -> Option<&'a str> {
        if let Some(node) = &self.node {
            return Some(node);
        }
        self.node_bound_claims
            .iter()
            .filter_map(|c| c.pinned_to.as_ref())
            .find_map(|(key, value)| {
                nodes
                    .iter()
                    .find(|n| {
                        if key == "metadata.name" {
                            &n.name == value
                        } else {
                            n.labels.get(key) == Some(value)
                        }
                    })
                    .map(|n| n.name.as_str())
            })
    }

    fn volumes(&self) -> String {
        let mut parts: Vec<String> = self
            .node_bound_claims
            .iter()
            .map(|c| format!("PersistentVolumeClaim {}", c.name))
            .collect();
        parts.extend(
            self.host_paths
                .iter()
                .map(|v| format!("hostPath volume {v}")),
        );
        join_and(&parts)
    }
}

/// Pods of one workload that already share a node or zone beyond its hard
/// spread, where at least one of them keeps data on its node.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SharedDomain {
    pub workload: String,
    /// `Deployment` or `StatefulSet`.
    pub kind: String,
    pub key: String,
    /// The node's or zone's value of `key`.
    pub domain: String,
    /// The constraint's `maxSkew`.
    pub max_skew: u64,
    /// The pods of the workload in the domain, sorted by name.
    pub pods: Vec<LivePod>,
}

impl SharedDomain {
    /// Format a one-line warning that names the pods, the storage that holds
    /// them to their node, what the rollout will do, and what to move first.
    pub fn describe(&self) -> String {
        let (one, _, on) = domain_noun(&self.key);
        let names: Vec<String> = self.pods.iter().map(|p| p.name.clone()).collect();
        let bound: Vec<String> = self
            .pods
            .iter()
            .filter(|p| p.node_bound())
            .map(|p| format!("{} ({})", p.name, p.volumes()))
            .collect();
        let claims = self.pods.iter().any(|p| !p.node_bound_claims.is_empty());
        let uses = if bound.len() == 1 { "uses" } else { "use" };
        let drained = if one == "node" {
            "that node".to_string()
        } else {
            format!("nodes {on} that {one}")
        };
        let placed = if self.pods.iter().all(|p| p.node.is_some()) {
            format!("run {on}")
        } else {
            format!("run {on} (or are Pending for)")
        };
        let consequence = if claims {
            format!(
                "During a rollout, a pod with a node-bound PersistentVolumeClaim can reschedule \
                 only onto its original node; while a sibling pod still runs there, the recreated \
                 pod stays Pending, stalls the rollout, and blocks draining {drained} under the \
                 PodDisruptionBudget."
            )
        } else {
            format!(
                "During a rollout, a recreated pod must move to another {one} (starting without \
                 the files stored on {}), or stay Pending until one is free.",
                self.domain
            )
        };
        let how = match (claims, self.kind.as_str()) {
            (true, "StatefulSet") => "delete its PersistentVolumeClaims first and then the pod; \
                 the StatefulSet will recreate the pod and empty claims (from \
                 volumeClaimTemplates) on a free node."
                .to_string(),
            (true, kind) => format!(
                "delete its PersistentVolumeClaims first and then the pod. The {kind} recreates \
                 the pod without recreating the claims, so the pod stays Pending until each claim \
                 exists again (`kix deploy` creates claims defined in the build; recreate any \
                 external claims yourself)."
            ),
            (false, kind) => format!(
                "delete the pod so the {kind} recreates it on a free node without its local files."
            ),
        };
        format!(
            "{}: pods {} {placed} the same {one} ({}), exceeding the planned DoNotSchedule spread \
             limit of {} per {one} ({}). {} {uses} node-bound storage. {consequence} Before \
             deploying, relocate all but {} of these pods off {}: {how} Moving a node-bound pod \
             discards its local data on {}, so do this only when the application can rebuild that \
             replica from its peers. This warning does not block deployment.",
            self.workload,
            join_and(&names),
            self.domain,
            self.max_skew,
            self.key,
            join_and(&bound),
            self.max_skew,
            self.domain,
            self.domain,
        )
    }
}

/// Join `items` as "a", "a and b", or "a, b, and c".
fn join_and(items: &[String]) -> String {
    match items {
        [] => String::new(),
        [one] => one.clone(),
        [a, b] => format!("{a} and {b}"),
        [rest @ .., last] => format!("{}, and {last}", rest.join(", ")),
    }
}

/// A hard spread constraint whose `minDomains` the cluster cannot reach, so
/// `maxSkew` caps the pods of its selector in each domain.
struct DomainLimit<'a> {
    key: &'a str,
    max_skew: u64,
    selector: Vec<Requirement>,
}

/// Return the limits of pod spec `pod`. A constraint with `matchLabelKeys`
/// counts only the new revision's pods, so the pods running today do not
/// hold it back, and it is left out. So is a missing or empty selector,
/// which the scheduler reads as selecting no pod, and a selector Kix cannot
/// read.
fn domain_limits<'a>(pod: &'a Value, nodes: &[NodeLabels]) -> Vec<DomainLimit<'a>> {
    pod.get("topologySpreadConstraints")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|c| {
            if c.get("whenUnsatisfiable").and_then(Value::as_str) != Some("DoNotSchedule")
                || selects_nothing(c)
                || c.get("matchLabelKeys")
                    .and_then(Value::as_array)
                    .is_some_and(|k| !k.is_empty())
            {
                return None;
            }
            let key = c.get("topologyKey").and_then(Value::as_str)?;
            let domains = nodes
                .iter()
                .filter_map(|n| n.labels.get(key))
                .collect::<BTreeSet<_>>()
                .len() as u64;
            let min_domains = c.get("minDomains").and_then(Value::as_u64)?;
            if min_domains <= domains {
                return None;
            }
            Some(DomainLimit {
                key,
                max_skew: c.get("maxSkew").and_then(Value::as_u64).unwrap_or(1),
                selector: label_selector(c.get("labelSelector")?)?,
            })
        })
        .collect()
}

/// Read a `labelSelector` as requirements. Return `None` for an operator
/// Kix does not know.
fn label_selector(selector: &Value) -> Option<Vec<Requirement>> {
    let mut requirements: Vec<Requirement> = selector
        .get("matchLabels")
        .and_then(Value::as_object)
        .into_iter()
        .flatten()
        .map(|(k, v)| Requirement {
            key: k.clone(),
            operator: Operator::In,
            values: vec![v.as_str().unwrap_or_default().to_string()],
        })
        .collect();
    requirements.extend(term_requirements(selector)?);
    Some(requirements)
}

/// Return the namespaces of the Deployments and StatefulSets in
/// `manifests` that carry a hard spread constraint, whose pods
/// [`assess_shared_domains`] reads.
pub fn shared_domain_namespaces(manifests: &[Value]) -> BTreeSet<String> {
    manifests
        .iter()
        .filter(|m| {
            let kind = GroupKind::of_manifest(m);
            (kind == kinds::DEPLOYMENT || kind == kinds::STATEFUL_SET)
                && pod_spec(m)
                    .and_then(|p| p.get("topologySpreadConstraints"))
                    .and_then(Value::as_array)
                    .is_some_and(|cs| {
                        cs.iter().any(|c| {
                            c.get("whenUnsatisfiable").and_then(Value::as_str)
                                == Some("DoNotSchedule")
                        })
                    })
        })
        .filter_map(|m| m.pointer("/metadata/namespace").and_then(Value::as_str))
        .map(str::to_string)
        .collect()
}

/// Find the Deployments and StatefulSets whose live pods already hold more
/// of a node or zone than the plan's hard spread allows, where one of those
/// pods keeps data on its node.
///
/// A rollout re-creates each pod. A pod whose volume is bound to its node
/// can only return there, and the sibling still running there holds it
/// Pending, so the rollout never finishes. Pods sharing a node without such
/// storage move to free nodes, so they are not reported.
pub fn assess_shared_domains(
    manifests: &[Value],
    nodes: &[NodeLabels],
    pods: &[LivePod],
) -> Vec<SharedDomain> {
    let node_by_name: BTreeMap<&str, &NodeLabels> =
        nodes.iter().map(|n| (n.name.as_str(), n)).collect();
    let mut found = Vec::new();
    for m in manifests {
        let kind = GroupKind::of_manifest(m);
        if kind != kinds::DEPLOYMENT && kind != kinds::STATEFUL_SET {
            continue;
        }
        let Some(namespace) = m.pointer("/metadata/namespace").and_then(Value::as_str) else {
            continue;
        };
        let Some(pod) = pod_spec(m) else { continue };
        for limit in domain_limits(pod, nodes) {
            let mut by_domain: BTreeMap<&str, Vec<&LivePod>> = BTreeMap::new();
            for p in pods.iter().filter(|p| {
                p.namespace == namespace && limit.selector.iter().all(|r| r.admits(&p.labels))
            }) {
                if let Some(domain) = p
                    .node_in(nodes)
                    .and_then(|node| node_by_name.get(node))
                    .and_then(|n| n.labels.get(limit.key))
                {
                    by_domain.entry(domain.as_str()).or_default().push(p);
                }
            }
            for (domain, mut sharing) in by_domain {
                if sharing.len() as u64 <= limit.max_skew || !sharing.iter().any(|p| p.node_bound())
                {
                    continue;
                }
                sharing.sort_by(|a, b| a.name.cmp(&b.name));
                found.push(SharedDomain {
                    workload: workload_name(m),
                    kind: m
                        .get("kind")
                        .and_then(Value::as_str)
                        .unwrap_or("?")
                        .to_string(),
                    key: limit.key.to_string(),
                    domain: domain.to_string(),
                    max_skew: limit.max_skew,
                    pods: sharing.into_iter().cloned().collect(),
                });
            }
        }
    }
    found
}

/// Result of listing the live pods for [`assess_shared_domains`].
#[derive(Debug)]
pub enum PodsOutcome {
    /// `claims_checked` is false when the account may not read
    /// PersistentVolumeClaims or PersistentVolumes, so only `hostPath`
    /// volumes were checked.
    Listed {
        pods: Vec<LivePod>,
        claims_checked: bool,
    },
    /// The account may not list pods, so the check is skipped.
    Forbidden,
}

/// Return the node labels that name one node each: `kubernetes.io/hostname`,
/// and any other label that at least two nodes carry with a different value
/// on each, such as a custom `cluster.topology.hostKey` or the
/// `openebs.io/nodeid` a ZFS local volume pins. A PersistentVolume whose
/// node affinity pins one of them holds its pod to one node. With one node
/// every label is unique, so only the hostname label counts.
pub fn host_keys(nodes: &[NodeLabels]) -> BTreeSet<String> {
    let all: Vec<&NodeLabels> = nodes.iter().collect();
    let mut keys = BTreeSet::from([HOSTNAME_KEY.to_string()]);
    for key in nodes.iter().flat_map(|n| n.labels.keys()) {
        if !keys.contains(key) && names_each_node(key, &all) {
            keys.insert(key.clone());
        }
    }
    keys
}

/// List the pods of `namespaces` that run or wait Pending, with the volumes
/// that tie each to one node. `host_keys` are the node labels that name one
/// node ([`host_keys`]).
pub async fn list_live_pods(
    client: &Client,
    namespaces: &BTreeSet<String>,
    host_keys: &BTreeSet<String>,
) -> Result<PodsOutcome, kube::Error> {
    let mut pods = Vec::new();
    let mut claims: BTreeMap<(String, String), String> = BTreeMap::new();
    let mut claims_checked = true;
    for ns in namespaces {
        let api: Api<Pod> = Api::namespaced(client.clone(), ns);
        match api.list(&ListParams::default()).await {
            Ok(list) => pods.extend(list.items),
            Err(e) if classify(&e) == FailureClass::Forbidden => return Ok(PodsOutcome::Forbidden),
            Err(e) => return Err(e),
        }
        if claims_checked {
            let api: Api<PersistentVolumeClaim> = Api::namespaced(client.clone(), ns);
            match api.list(&ListParams::default()).await {
                Ok(list) => {
                    for pvc in list.items {
                        if let (Some(name), Some(volume)) =
                            (pvc.metadata.name, pvc.spec.and_then(|s| s.volume_name))
                        {
                            claims.insert((ns.clone(), name), volume);
                        }
                    }
                }
                Err(e) if classify(&e) == FailureClass::Forbidden => claims_checked = false,
                Err(e) => return Err(e),
            }
        }
    }
    let mut bound_volumes = BTreeMap::new();
    if claims_checked && !claims.is_empty() {
        let api: Api<PersistentVolume> = Api::all(client.clone());
        match api.list(&ListParams::default()).await {
            Ok(list) => {
                bound_volumes = list
                    .items
                    .iter()
                    .filter_map(|pv| {
                        let pin = volume_pin(pv.spec.as_ref()?, host_keys)?;
                        Some((pv.metadata.name.clone()?, pin))
                    })
                    .collect();
            }
            Err(e) if classify(&e) == FailureClass::Forbidden => claims_checked = false,
            Err(e) => return Err(e),
        }
    }
    let pods = pods
        .iter()
        .filter_map(|p| live_pod(p, &claims, &bound_volumes))
        .collect();
    Ok(PodsOutcome::Listed {
        pods,
        claims_checked,
    })
}

/// Return how a PersistentVolume holds its pod to one node, or `None` when it
/// does not. A `local` or `hostPath` volume holds it, with the node its
/// affinity names if any. Otherwise the volume holds it only when every term
/// of its required node affinity pins a hostname label (one of `host_keys`)
/// or the node's name to one value. Affinity on a zone alone, as cloud block
/// storage carries, lets the pod move to another node in the zone.
fn volume_pin(
    spec: &PersistentVolumeSpec,
    host_keys: &BTreeSet<String>,
) -> Option<Option<(String, String)>> {
    let terms = spec
        .node_affinity
        .as_ref()
        .and_then(|a| a.required.as_ref())
        .map(|r| r.node_selector_terms.as_slice())
        .unwrap_or_default();
    let pin_of = |term: &k8s_openapi::api::core::v1::NodeSelectorTerm| {
        let one = |key: &str, operator: &str, values: &Option<Vec<String>>| match values.as_deref()
        {
            Some([value]) if operator == "In" => Some((key.to_string(), value.clone())),
            _ => None,
        };
        term.match_expressions
            .iter()
            .flatten()
            .filter(|e| host_keys.contains(&e.key))
            .find_map(|e| one(&e.key, &e.operator, &e.values))
            .or_else(|| {
                term.match_fields
                    .iter()
                    .flatten()
                    .filter(|f| f.key == "metadata.name")
                    .find_map(|f| one(&f.key, &f.operator, &f.values))
            })
    };
    let pins: Vec<Option<(String, String)>> = terms.iter().map(pin_of).collect();
    let pinned = !pins.is_empty() && pins.iter().all(Option::is_some);
    let first = pins.into_iter().flatten().next();
    (spec.local.is_some() || spec.host_path.is_some() || pinned).then_some(first)
}

/// Reduce `pod` to a [`LivePod`], or `None` when it is terminating or
/// finished. `claims` maps a claim to its volume's name, and `bound_volumes`
/// maps each volume that holds its pod to one node to the node it pins.
fn live_pod(
    pod: &Pod,
    claims: &BTreeMap<(String, String), String>,
    bound_volumes: &BTreeMap<String, Option<(String, String)>>,
) -> Option<LivePod> {
    if pod.metadata.deletion_timestamp.is_some() {
        return None;
    }
    let phase = pod.status.as_ref().and_then(|s| s.phase.as_deref());
    if matches!(phase, Some("Succeeded" | "Failed")) {
        return None;
    }
    let spec = pod.spec.as_ref()?;
    let namespace = pod.metadata.namespace.clone()?;
    let volumes = spec.volumes.as_deref().unwrap_or_default();
    let node_bound_claims = volumes
        .iter()
        .filter_map(|v| v.persistent_volume_claim.as_ref())
        .filter_map(|c| {
            let volume = claims.get(&(namespace.clone(), c.claim_name.clone()))?;
            Some(BoundClaim {
                name: c.claim_name.clone(),
                pinned_to: bound_volumes.get(volume)?.clone(),
            })
        })
        .collect();
    let host_paths = volumes
        .iter()
        .filter(|v| v.host_path.is_some())
        .map(|v| v.name.clone())
        .collect();
    Some(LivePod {
        namespace,
        name: pod.metadata.name.clone()?,
        node: spec.node_name.clone(),
        labels: pod
            .metadata
            .labels
            .clone()
            .unwrap_or_default()
            .into_iter()
            .collect(),
        node_bound_claims,
        host_paths,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn deployment(name: &str, constraints: Value) -> Value {
        json!({
            "apiVersion": "apps/v1", "kind": "Deployment",
            "metadata": { "name": name, "namespace": "app" },
            "spec": { "template": { "spec": { "topologySpreadConstraints": constraints } } }
        })
    }

    fn node(name: &str, labels: &[(&str, &str)], placeable: bool) -> NodeLabels {
        let taints = if placeable {
            vec![]
        } else {
            vec![taint(
                "node-role.kubernetes.io/control-plane",
                None,
                "NoSchedule",
            )]
        };
        NodeLabels {
            name: name.to_string(),
            labels: labels
                .iter()
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .collect(),
            unschedulable: false,
            taints,
        }
    }

    fn taint(key: &str, value: Option<&str>, effect: &str) -> Taint {
        Taint {
            key: key.to_string(),
            value: value.map(str::to_string),
            effect: effect.to_string(),
            ..Taint::default()
        }
    }

    const RACK: &str = "topology.example.com/rack";
    const HOST: &str = "kubernetes.io/hostname";

    #[test]
    fn keys_are_split_by_strictness_and_read_every_pod_template() {
        let manifests = vec![
            deployment(
                "web",
                json!([
                    { "topologyKey": RACK, "whenUnsatisfiable": "DoNotSchedule" },
                    { "topologyKey": HOST, "whenUnsatisfiable": "ScheduleAnyway" },
                ]),
            ),
            json!({
                "apiVersion": "batch/v1", "kind": "CronJob", "metadata": { "name": "tick", "namespace": "app" },
                "spec": { "jobTemplate": { "spec": { "template": { "spec": { "affinity": {
                    "podAntiAffinity": {
                        "requiredDuringSchedulingIgnoredDuringExecution": [ { "topologyKey": HOST } ],
                        "preferredDuringSchedulingIgnoredDuringExecution": [
                            { "weight": 1, "podAffinityTerm": { "topologyKey": RACK } }
                        ]
                    }
                } } } } } }
            }),
            json!({ "apiVersion": "v1", "kind": "Service", "metadata": { "name": "svc" }, "spec": {} }),
        ];
        let keys = topology_keys(&manifests);
        assert_eq!(keys.len(), 2);
        assert_eq!(
            keys[RACK].hard,
            BTreeSet::from(["Deployment/web@app".to_string()])
        );
        assert_eq!(
            keys[RACK].soft,
            BTreeSet::from(["CronJob/tick@app".to_string()])
        );
        assert_eq!(
            keys[HOST].hard,
            BTreeSet::from(["CronJob/tick@app".to_string()])
        );
        assert_eq!(
            keys[HOST].soft,
            BTreeSet::from(["Deployment/web@app".to_string()])
        );
    }

    #[test]
    fn a_hard_key_no_node_carries_is_a_warning_naming_pending() {
        let keys = topology_keys(&[deployment(
            "web",
            json!([{ "topologyKey": RACK, "whenUnsatisfiable": "DoNotSchedule" }]),
        )]);
        let nodes = vec![
            node("w1", &[(HOST, "w1")], true),
            node("w2", &[(HOST, "w2")], true),
            // The tainted control plane lacks the label too, and must not
            // count: nodeTaintsPolicy Honor excludes it anyway.
            node("cp", &[(HOST, "cp")], false),
        ];
        let findings = assess(&keys, &nodes);
        assert_eq!(findings.len(), 1);
        let f = &findings[0];
        assert!(f.is_warning());
        assert_eq!(f.missing, vec!["w1", "w2"]);
        assert_eq!(f.placeable, 2);
        let line = f.describe();
        assert!(
            line.starts_with(
                "none of the 2 schedulable nodes carries the label topology.example.com/rack"
            ),
            "{line}"
        );
        assert!(
            line.contains("Deployment/web@app must spread on it: every replica would stay Pending"),
            "{line}"
        );
        assert!(
            line.contains("cluster.topology.zoneKey and hostKey"),
            "{line}"
        );
    }

    #[test]
    fn a_hard_key_some_nodes_lack_names_those_nodes() {
        let keys = topology_keys(&[deployment(
            "web",
            json!([{ "topologyKey": RACK, "whenUnsatisfiable": "DoNotSchedule" }]),
        )]);
        let nodes = vec![
            node("w1", &[(RACK, "a")], true),
            node("w2", &[(RACK, "b")], true),
            node("w3", &[], true),
        ];
        let findings = assess(&keys, &nodes);
        assert_eq!(findings.len(), 1);
        let line = findings[0].describe();
        assert!(
            line.starts_with(
                "1 of 3 schedulable nodes lack the label topology.example.com/rack (w3)"
            ),
            "{line}"
        );
        assert!(line.ends_with("those nodes cannot take its pods"), "{line}");
    }

    #[test]
    fn a_soft_key_is_reported_only_when_no_node_carries_it() {
        let keys = topology_keys(&[deployment(
            "web",
            json!([{ "topologyKey": RACK, "whenUnsatisfiable": "ScheduleAnyway" }]),
        )]);
        let partial = vec![node("w1", &[(RACK, "a")], true), node("w2", &[], true)];
        assert!(assess(&keys, &partial).is_empty());

        let none = vec![node("w1", &[], true), node("w2", &[], true)];
        let findings = assess(&keys, &none);
        assert_eq!(findings.len(), 1);
        assert!(!findings[0].is_warning());
        assert!(
            findings[0]
                .describe()
                .ends_with("best-effort spread of Deployment/web@app on it has no effect")
        );
    }

    #[test]
    fn labelled_nodes_and_no_placeable_nodes_produce_nothing() {
        let keys = topology_keys(&[deployment(
            "web",
            json!([{ "topologyKey": RACK, "whenUnsatisfiable": "DoNotSchedule" }]),
        )]);
        let labelled = vec![
            node("w1", &[(RACK, "a")], true),
            node("w2", &[(RACK, "b")], true),
        ];
        assert!(assess(&keys, &labelled).is_empty());
        let only_tainted = vec![node("cp", &[], false)];
        assert!(assess(&keys, &only_tainted).is_empty());
    }

    #[test]
    fn many_workloads_are_truncated_in_the_line() {
        let keys = topology_keys(
            &["a", "b", "c", "d", "e"]
                .iter()
                .map(|n| {
                    deployment(
                        n,
                        json!([{ "topologyKey": RACK, "whenUnsatisfiable": "DoNotSchedule" }]),
                    )
                })
                .collect::<Vec<_>>(),
        );
        let findings = assess(&keys, &[node("w1", &[], true)]);
        let line = findings[0].describe();
        assert!(
            line.contains("Deployment/a@app, Deployment/b@app, Deployment/c@app and 2 more"),
            "{line}"
        );
    }

    #[test]
    fn node_reduction_marks_cordoned_and_tainted_nodes_unplaceable() {
        let n: Node = serde_json::from_value(json!({
            "metadata": { "name": "cp", "labels": { HOST: "cp" } },
            "spec": { "taints": [ { "key": "node-role.kubernetes.io/control-plane", "effect": "NoSchedule" } ] }
        }))
        .unwrap();
        let reduced = node_labels(&n);
        assert_eq!(reduced.name, "cp");
        assert!(!reduced.placeable());
        assert_eq!(reduced.labels.get(HOST).map(String::as_str), Some("cp"));

        let n: Node = serde_json::from_value(json!({
            "metadata": { "name": "w1" },
            "spec": { "unschedulable": true }
        }))
        .unwrap();
        assert!(!node_labels(&n).placeable());

        let n: Node = serde_json::from_value(json!({
            "metadata": { "name": "w2" },
            "spec": { "taints": [ { "key": "soft", "effect": "PreferNoSchedule" } ] }
        }))
        .unwrap();
        assert!(node_labels(&n).placeable());
    }

    /// Build a workload of `kind` with `replicas` and the given pod spec.
    fn workload(kind: &str, name: &str, replicas: u64, pod: Value) -> Value {
        json!({
            "apiVersion": "apps/v1", "kind": kind,
            "metadata": { "name": name, "namespace": "app" },
            "spec": { "replicas": replicas, "template": { "spec": pod } }
        })
    }

    fn host_spread(max_skew: u64, min_domains: bool) -> Value {
        let mut c = json!({
            "topologyKey": HOST, "whenUnsatisfiable": "DoNotSchedule", "maxSkew": max_skew,
            "labelSelector": { "matchLabels": { "app": "web" } }
        });
        if min_domains {
            c["minDomains"] = json!(2147483647);
        }
        json!({ "topologySpreadConstraints": [c] })
    }

    fn hosts(names: &[&str]) -> Vec<NodeLabels> {
        names
            .iter()
            .map(|n| node(n, &[(HOST, n), ("pool", "general")], true))
            .collect()
    }

    #[test]
    fn more_replicas_than_enforced_nodes_leaves_the_rest_pending() {
        let m = workload("Deployment", "web", 5, host_spread(1, true));
        let found = assess_replica_fit(&[m], &hosts(&["w1", "w2", "w3"]));
        assert_eq!(found.len(), 1);
        assert_eq!(
            found[0].describe(),
            "Deployment/web@app requests 5 replicas, but its DoNotSchedule spread allows at most \
             1 per node (kubernetes.io/hostname). Across 3 usable nodes, at most 3 can be \
             scheduled, leaving 2 Pending. Pending replicas count against its PodDisruptionBudget \
             and can block node drains. This warning does not block deployment. Add nodes, lower \
             the replica count, or set replicasPerDomain to allow more replicas per node."
        );
    }

    #[test]
    fn a_larger_max_skew_raises_the_capacity() {
        let m = workload("Deployment", "web", 5, host_spread(2, true));
        assert!(assess_replica_fit(&[m], &hosts(&["w1", "w2", "w3"])).is_empty());
    }

    #[test]
    fn replicas_within_capacity_produce_nothing() {
        let m = workload("Deployment", "web", 3, host_spread(1, true));
        assert!(assess_replica_fit(&[m], &hosts(&["w1", "w2", "w3"])).is_empty());
    }

    #[test]
    fn a_hard_spread_without_min_domains_warns_that_replicas_share_a_node() {
        let m = workload("StatefulSet", "valkey", 3, host_spread(1, false));
        let found = assess_replica_fit(&[m], &hosts(&["w1", "w2"]));
        assert_eq!(found.len(), 1);
        assert!(!found[0].enforced);
        assert_eq!(
            found[0].describe(),
            "StatefulSet/valkey@app requests 3 replicas with a DoNotSchedule spread on \
             kubernetes.io/hostname, but its pods can use only 2 nodes, so more than 1 will run \
             on the same node. Because the constraint does not set minDomains above the node \
             count, a node drain can also place an evicted replica on a surviving node alongside \
             another replica, where it stays. Kix does not block the deploy. Add nodes, lower the \
             replica count, or remove custom topologySpreadConstraints so Kix derives spread from \
             the availability level."
        );
    }

    #[test]
    fn a_soft_spread_and_a_workload_without_replicas_produce_nothing() {
        let soft = workload(
            "Deployment",
            "web",
            5,
            json!({ "topologySpreadConstraints": [
                { "topologyKey": HOST, "whenUnsatisfiable": "ScheduleAnyway", "maxSkew": 1 }
            ] }),
        );
        let mut autoscaled = workload("Deployment", "api", 5, host_spread(1, true));
        autoscaled["spec"]
            .as_object_mut()
            .unwrap()
            .remove("replicas");
        assert!(assess_replica_fit(&[soft, autoscaled], &hosts(&["w1"])).is_empty());
    }

    #[test]
    fn a_cordon_and_passing_node_taints_still_count() {
        let m = workload("Deployment", "web", 3, host_spread(1, true));
        let mut nodes = hosts(&["w1", "w2", "w3"]);
        nodes[0].unschedulable = true;
        nodes[0].taints = vec![taint(
            "node.kubernetes.io/unschedulable",
            None,
            "NoSchedule",
        )];
        nodes[1].taints = vec![taint("node.kubernetes.io/unreachable", None, "NoExecute")];
        assert!(assess_replica_fit(&[m], &nodes).is_empty());
    }

    #[test]
    fn an_untolerated_taint_removes_a_node_and_a_toleration_restores_it() {
        let mut nodes = hosts(&["w1", "w2", "w3"]);
        nodes[2].taints = vec![taint("dedicated", Some("db"), "NoSchedule")];

        let untolerated = workload("Deployment", "web", 3, host_spread(1, true));
        let found = assess_replica_fit(&[untolerated], &nodes);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].domains, 2);

        for toleration in [
            json!({ "key": "dedicated", "operator": "Exists" }),
            json!({ "operator": "Exists" }),
            json!({ "key": "dedicated", "operator": "Equal", "value": "db", "effect": "NoSchedule" }),
            json!({ "key": "dedicated", "value": "db" }),
        ] {
            let mut pod = host_spread(1, true);
            pod["tolerations"] = json!([toleration]);
            let m = workload("Deployment", "web", 3, pod);
            assert!(assess_replica_fit(&[m], &nodes).is_empty(), "{toleration}");
        }

        for toleration in [
            json!({ "key": "dedicated", "operator": "Equal", "value": "cache" }),
            json!({ "key": "dedicated", "operator": "Exists", "effect": "NoExecute" }),
        ] {
            let mut pod = host_spread(1, true);
            pod["tolerations"] = json!([toleration]);
            let m = workload("Deployment", "web", 3, pod);
            assert_eq!(assess_replica_fit(&[m], &nodes).len(), 1, "{toleration}");
        }
    }

    #[test]
    fn a_node_selector_removes_nodes_it_does_not_match() {
        let mut nodes = hosts(&["w1", "w2", "w3"]);
        nodes[2].labels.insert("pool".into(), "gpu".into());
        let mut pod = host_spread(1, true);
        pod["nodeSelector"] = json!({ "pool": "general" });
        let found = assess_replica_fit(&[workload("Deployment", "web", 3, pod)], &nodes);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].domains, 2);
    }

    #[test]
    fn required_node_affinity_in_and_not_in_choose_the_nodes() {
        let mut nodes = hosts(&["w1", "w2", "w3"]);
        nodes[2].labels.insert("pool".into(), "gpu".into());
        let affinity = |op: &str| {
            let mut pod = host_spread(1, true);
            pod["affinity"] = json!({ "nodeAffinity": {
                "requiredDuringSchedulingIgnoredDuringExecution": { "nodeSelectorTerms": [
                    { "matchExpressions": [ { "key": "pool", "operator": op, "values": ["gpu"] } ] }
                ] }
            } });
            workload("Deployment", "web", 2, pod)
        };
        let in_gpu = assess_replica_fit(&[affinity("In")], &nodes);
        assert_eq!(in_gpu.len(), 1);
        assert_eq!(in_gpu[0].domains, 1);
        assert!(assess_replica_fit(&[affinity("NotIn")], &nodes).is_empty());
    }

    #[test]
    fn match_fields_or_a_numeric_operator_skips_the_workload() {
        let nodes = hosts(&["w1"]);
        for term in [
            json!({ "matchFields": [ { "key": "metadata.name", "operator": "In", "values": ["w1"] } ] }),
            json!({ "matchExpressions": [ { "key": "cores", "operator": "Gt", "values": ["4"] } ] }),
        ] {
            let mut pod = host_spread(1, true);
            pod["affinity"] = json!({ "nodeAffinity": {
                "requiredDuringSchedulingIgnoredDuringExecution": { "nodeSelectorTerms": [term] }
            } });
            let m = workload("Deployment", "web", 5, pod);
            assert!(assess_replica_fit(&[m], &nodes).is_empty());
        }
    }

    #[test]
    fn a_zone_spread_counts_distinct_zones() {
        let nodes = vec![
            node("w1", &[(ZONE_KEY, "a")], true),
            node("w2", &[(ZONE_KEY, "a")], true),
            node("w3", &[(ZONE_KEY, "b")], true),
        ];
        let m = workload(
            "StatefulSet",
            "db",
            3,
            json!({ "topologySpreadConstraints": [{
                "topologyKey": ZONE_KEY, "whenUnsatisfiable": "DoNotSchedule",
                "maxSkew": 1, "minDomains": 2147483647,
                "labelSelector": { "matchLabels": { "app": "db" } }
            }] }),
        );
        let found = assess_replica_fit(&[m], &nodes);
        assert_eq!(found.len(), 1);
        assert!(
            found[0]
                .describe()
                .contains("allows at most 1 per zone (topology.kubernetes.io/zone). Across 2 usable zones, at most 2 can be scheduled, leaving 1 Pending"),
            "{}",
            found[0].describe()
        );
    }

    fn db_set(constraint: Value) -> Value {
        json!({
            "apiVersion": "apps/v1", "kind": "StatefulSet",
            "metadata": { "name": "db", "namespace": "app" },
            "spec": { "replicas": 3, "template": { "spec": {
                "topologySpreadConstraints": [constraint]
            } } }
        })
    }

    fn limit_on(key: &str, max_skew: u64) -> Value {
        json!({
            "topologyKey": key, "whenUnsatisfiable": "DoNotSchedule", "maxSkew": max_skew,
            "minDomains": 2147483647, "labelSelector": { "matchLabels": { "app": "db" } }
        })
    }

    fn live(name: &str, node: &str, claims: &[&str], host_paths: &[&str]) -> LivePod {
        LivePod {
            namespace: "app".to_string(),
            name: name.to_string(),
            node: Some(node.to_string()),
            labels: BTreeMap::from([("app".to_string(), "db".to_string())]),
            node_bound_claims: claims
                .iter()
                .map(|c| BoundClaim {
                    name: c.to_string(),
                    pinned_to: Some((HOST.to_string(), node.to_string())),
                })
                .collect(),
            host_paths: host_paths.iter().map(|v| v.to_string()).collect(),
        }
    }

    fn named_hosts(names: &[&str]) -> Vec<NodeLabels> {
        names.iter().map(|n| node(n, &[(HOST, n)], true)).collect()
    }

    #[test]
    fn siblings_sharing_a_node_with_local_volumes_are_reported() {
        let pods = [
            live("db-0", "w1", &["data-db-0"], &[]),
            live("db-1", "w2", &["data-db-1"], &[]),
            live("db-2", "w1", &["data-db-2"], &[]),
        ];
        let found = assess_shared_domains(
            &[db_set(limit_on(HOST, 1))],
            &named_hosts(&["w1", "w2", "w3"]),
            &pods,
        );
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].domain, "w1");
        assert_eq!(
            found[0].describe(),
            "StatefulSet/db@app: pods db-0 and db-2 run on the same node (w1), exceeding the \
             planned DoNotSchedule spread limit of 1 per node (kubernetes.io/hostname). db-0 \
             (PersistentVolumeClaim data-db-0) and db-2 (PersistentVolumeClaim data-db-2) use \
             node-bound storage. During a rollout, a pod with a node-bound PersistentVolumeClaim \
             can reschedule only onto its original node; while a sibling pod still runs there, \
             the recreated pod stays Pending, stalls the rollout, and blocks draining that node \
             under the PodDisruptionBudget. Before deploying, relocate all but 1 of these pods \
             off w1: delete its PersistentVolumeClaims first and then the pod; the StatefulSet \
             will recreate the pod and empty claims (from volumeClaimTemplates) on a free node. \
             Moving a node-bound pod discards its local data on w1, so do this only when the \
             application can rebuild that replica from its peers. This warning does not block \
             deployment."
        );
    }

    #[test]
    fn siblings_sharing_a_node_without_node_bound_volumes_are_not_reported() {
        let pods = [live("db-0", "w1", &[], &[]), live("db-2", "w1", &[], &[])];
        let found = assess_shared_domains(
            &[db_set(limit_on(HOST, 1))],
            &named_hosts(&["w1", "w2", "w3"]),
            &pods,
        );
        assert!(found.is_empty());
    }

    #[test]
    fn nodes_within_max_skew_are_not_reported() {
        let pods = [
            live("db-0", "w1", &["data-db-0"], &[]),
            live("db-1", "w2", &["data-db-1"], &[]),
            live("db-2", "w1", &["data-db-2"], &[]),
        ];
        let nodes = named_hosts(&["w1", "w2", "w3"]);
        assert!(assess_shared_domains(&[db_set(limit_on(HOST, 2))], &nodes, &pods).is_empty());
        let spread = |p: &[LivePod]| assess_shared_domains(&[db_set(limit_on(HOST, 1))], &nodes, p);
        assert!(spread(&pods[..2]).is_empty());
    }

    #[test]
    fn a_host_path_volume_counts_as_node_bound() {
        let pods = [
            live("db-0", "w1", &[], &["data"]),
            live("db-2", "w1", &[], &[]),
        ];
        let found = assess_shared_domains(
            &[db_set(limit_on(HOST, 1))],
            &named_hosts(&["w1", "w2", "w3"]),
            &pods,
        );
        assert_eq!(found.len(), 1);
        let text = found[0].describe();
        assert!(
            text.contains("db-0 (hostPath volume data) uses node-bound storage"),
            "{text}"
        );
        assert!(text.contains("must move to another node"), "{text}");
    }

    #[test]
    fn only_pods_the_selector_matches_in_the_namespace_count() {
        let mut other_app = live("cache-0", "w1", &["data-cache-0"], &[]);
        other_app.labels.insert("app".into(), "cache".into());
        let mut other_ns = live("db-9", "w1", &["data-db-9"], &[]);
        other_ns.namespace = "elsewhere".into();
        let pods = [live("db-0", "w1", &["data-db-0"], &[]), other_app, other_ns];
        let nodes = named_hosts(&["w1", "w2", "w3"]);
        assert!(assess_shared_domains(&[db_set(limit_on(HOST, 1))], &nodes, &pods).is_empty());

        let mut expressions = limit_on(HOST, 1);
        expressions["labelSelector"] = json!({ "matchExpressions": [
            { "key": "app", "operator": "In", "values": ["db", "cache"] }
        ] });
        assert_eq!(
            assess_shared_domains(&[db_set(expressions)], &nodes, &pods).len(),
            1
        );
    }

    #[test]
    fn a_zone_limit_groups_pods_by_zone() {
        let nodes = vec![
            node("w1", &[(ZONE_KEY, "a")], true),
            node("w2", &[(ZONE_KEY, "a")], true),
            node("w3", &[(ZONE_KEY, "b")], true),
        ];
        let pods = [
            live("db-0", "w1", &["data-db-0"], &[]),
            live("db-1", "w2", &[], &[]),
        ];
        let found = assess_shared_domains(&[db_set(limit_on(ZONE_KEY, 1))], &nodes, &pods);
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].domain, "a");
        let text = found[0].describe();
        assert!(text.contains("run in the same zone (a)"), "{text}");
        assert!(
            text.contains("blocks draining nodes in that zone"),
            "{text}"
        );
    }

    #[test]
    fn a_soft_unenforced_or_revision_scoped_spread_is_not_read() {
        let pods = [
            live("db-0", "w1", &["data-db-0"], &[]),
            live("db-2", "w1", &["data-db-2"], &[]),
        ];
        let nodes = named_hosts(&["w1", "w2", "w3"]);
        let mut soft = limit_on(HOST, 1);
        soft["whenUnsatisfiable"] = json!("ScheduleAnyway");
        let mut unenforced = limit_on(HOST, 1);
        unenforced["minDomains"] = json!(3);
        let mut revisions = limit_on(HOST, 1);
        revisions["matchLabelKeys"] = json!(["pod-template-hash"]);
        for c in [soft, unenforced, revisions] {
            assert!(
                assess_shared_domains(&[db_set(c.clone())], &nodes, &pods).is_empty(),
                "{c}"
            );
        }
        assert_eq!(
            shared_domain_namespaces(&[db_set(limit_on(HOST, 1))]),
            BTreeSet::from(["app".to_string()])
        );
    }

    #[test]
    fn a_live_pod_keeps_only_claims_bound_to_a_node() {
        let pod: Pod = serde_json::from_value(json!({
            "metadata": { "name": "db-0", "namespace": "app", "labels": { "app": "db" } },
            "spec": { "nodeName": "w1", "containers": [], "volumes": [
                { "name": "data", "persistentVolumeClaim": { "claimName": "data-db-0" } },
                { "name": "shared", "persistentVolumeClaim": { "claimName": "shared" } },
                { "name": "logs", "hostPath": { "path": "/var/log" } }
            ] }
        }))
        .unwrap();
        let claims = BTreeMap::from([
            (
                ("app".to_string(), "data-db-0".to_string()),
                "pv-local".to_string(),
            ),
            (
                ("app".to_string(), "shared".to_string()),
                "pv-nfs".to_string(),
            ),
        ]);
        let pin = Some((HOST.to_string(), "w1".to_string()));
        let bound = BTreeMap::from([("pv-local".to_string(), pin.clone())]);
        let p = live_pod(&pod, &claims, &bound).unwrap();
        assert_eq!(
            p.node_bound_claims,
            vec![BoundClaim {
                name: "data-db-0".to_string(),
                pinned_to: pin,
            }]
        );
        assert_eq!(p.host_paths, vec!["logs".to_string()]);

        // A Pending pod is kept, so its volume's node can place it.
        let mut unscheduled = pod.clone();
        unscheduled.spec.as_mut().unwrap().node_name = None;
        assert_eq!(live_pod(&unscheduled, &claims, &bound).unwrap().node, None);
        let mut terminating = pod;
        terminating.metadata.deletion_timestamp =
            Some(k8s_openapi::apimachinery::pkg::apis::meta::v1::Time(
                serde_json::from_value(json!("2026-01-01T00:00:00Z")).unwrap(),
            ));
        assert!(live_pod(&terminating, &claims, &bound).is_none());
    }

    fn pv(spec: Value) -> PersistentVolumeSpec {
        serde_json::from_value(spec).unwrap()
    }

    fn affinity_on(key: &str, values: &[&str]) -> Value {
        json!({ "nodeAffinity": { "required": { "nodeSelectorTerms": [
            { "matchExpressions": [ { "key": key, "operator": "In", "values": values } ] }
        ] } } })
    }

    #[test]
    fn a_hostname_pinned_volume_is_node_bound() {
        let keys = BTreeSet::from([HOST.to_string(), "example.com/host".to_string()]);
        let w1 = Some((HOST.to_string(), "w1".to_string()));
        assert_eq!(
            volume_pin(&pv(affinity_on(HOST, &["w1"])), &keys),
            Some(w1.clone())
        );
        assert_eq!(
            volume_pin(&pv(affinity_on("example.com/host", &["h1"])), &keys),
            Some(Some(("example.com/host".to_string(), "h1".to_string())))
        );
        let by_name = json!({ "nodeAffinity": { "required": { "nodeSelectorTerms": [
            { "matchFields": [ { "key": "metadata.name", "operator": "In", "values": ["w2"] } ] }
        ] } } });
        assert_eq!(
            volume_pin(&pv(by_name), &keys),
            Some(Some(("metadata.name".to_string(), "w2".to_string())))
        );
        let mut local = affinity_on(HOST, &["w1"]);
        local["local"] = json!({ "path": "/mnt" });
        assert_eq!(volume_pin(&pv(local), &keys), Some(w1));
        assert_eq!(
            volume_pin(&pv(json!({ "hostPath": { "path": "/mnt" } })), &keys),
            Some(None)
        );
        assert_eq!(
            volume_pin(&pv(json!({ "nfs": { "server": "s", "path": "/" } })), &keys),
            None
        );
    }

    #[test]
    fn a_zone_only_volume_affinity_is_not_node_bound() {
        let keys = BTreeSet::from([HOST.to_string()]);
        assert_eq!(volume_pin(&pv(affinity_on(ZONE_KEY, &["a"])), &keys), None);
        // Two hostnames let the pod move between them.
        assert_eq!(
            volume_pin(&pv(affinity_on(HOST, &["w1", "w2"])), &keys),
            None
        );
    }

    #[test]
    fn host_keys_add_a_custom_label_that_names_each_node() {
        let nodes = vec![
            node("w1", &[("example.com/host", "h1"), (ZONE_KEY, "a")], true),
            node("w2", &[("example.com/host", "h2"), (ZONE_KEY, "a")], true),
        ];
        assert_eq!(
            host_keys(&nodes),
            BTreeSet::from([HOST.to_string(), "example.com/host".to_string()])
        );
        // With one node every label is unique, so only the hostname counts.
        assert_eq!(host_keys(&nodes[..1]), BTreeSet::from([HOST.to_string()]));
    }

    #[test]
    fn a_zfs_local_volume_pinned_by_node_id_is_node_bound() {
        let nodes: Vec<NodeLabels> = ["w1", "w2", "w3"]
            .iter()
            .map(|n| node(n, &[(HOST, n), ("openebs.io/nodeid", n)], true))
            .collect();
        let keys = host_keys(&nodes);
        let mut zfs = affinity_on("openebs.io/nodeid", &["w1"]);
        zfs["csi"] = json!({ "driver": "zfs.csi.openebs.io", "volumeHandle": "pvc-1" });
        assert_eq!(
            volume_pin(&pv(zfs), &keys),
            Some(Some(("openebs.io/nodeid".to_string(), "w1".to_string())))
        );
    }

    #[test]
    fn a_pending_pod_counts_on_the_node_its_volume_pins() {
        let mut waiting = live("db-2", "w1", &["data-db-2"], &[]);
        waiting.node = None;
        let pods = [
            live("db-0", "w1", &["data-db-0"], &[]),
            live("db-1", "w2", &["data-db-1"], &[]),
            waiting.clone(),
        ];
        let found = assess_shared_domains(
            &[db_set(limit_on(HOST, 1))],
            &named_hosts(&["w1", "w2", "w3"]),
            &pods,
        );
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].domain, "w1");
        let text = found[0].describe();
        assert!(
            text.contains("pods db-0 and db-2 run on (or are Pending for) the same node (w1)"),
            "{text}"
        );
        // A Pending pod whose volume names no node is not counted.
        waiting.node_bound_claims[0].pinned_to = None;
        let pods = [live("db-0", "w1", &["data-db-0"], &[]), waiting];
        assert!(
            assess_shared_domains(
                &[db_set(limit_on(HOST, 1))],
                &named_hosts(&["w1", "w2", "w3"]),
                &pods
            )
            .is_empty()
        );
    }

    #[test]
    fn the_move_advice_follows_the_controller() {
        let deployment = json!({
            "apiVersion": "apps/v1", "kind": "Deployment",
            "metadata": { "name": "db", "namespace": "app" },
            "spec": { "replicas": 3, "template": { "spec": {
                "topologySpreadConstraints": [limit_on(HOST, 1)]
            } } }
        });
        let nodes = named_hosts(&["w1", "w2", "w3"]);
        let claimed = [
            live("db-a", "w1", &["data"], &[]),
            live("db-b", "w1", &[], &[]),
        ];
        let text = assess_shared_domains(std::slice::from_ref(&deployment), &nodes, &claimed)[0]
            .describe();
        assert!(
            text.contains(
                "The Deployment recreates the pod without recreating the claims, so the pod stays \
                 Pending until each claim exists again"
            ),
            "{text}"
        );
        assert!(!text.contains("volumeClaimTemplates"), "{text}");
        let host_path = [
            live("db-a", "w1", &[], &["cache"]),
            live("db-b", "w1", &[], &[]),
        ];
        let text = assess_shared_domains(&[deployment], &nodes, &host_path)[0].describe();
        assert!(
            text.contains("delete the pod so the Deployment recreates it on a free node"),
            "{text}"
        );
    }

    #[test]
    fn an_empty_selector_limits_nothing() {
        let pods = [
            live("db-0", "w1", &["data-db-0"], &[]),
            live("db-2", "w1", &["data-db-2"], &[]),
        ];
        let nodes = named_hosts(&["w1", "w2", "w3"]);
        let mut empty = limit_on(HOST, 1);
        empty["labelSelector"] = json!({});
        let mut missing = limit_on(HOST, 1);
        missing.as_object_mut().unwrap().remove("labelSelector");
        for c in [empty, missing] {
            assert!(
                assess_shared_domains(&[db_set(c.clone())], &nodes, &pods).is_empty(),
                "{c}"
            );
            let m = workload(
                "StatefulSet",
                "db",
                5,
                json!({ "topologySpreadConstraints": [c] }),
            );
            assert!(assess_replica_fit(&[m], &nodes).is_empty());
        }
    }

    fn zoned_hosts(zones: &[(&str, &str)]) -> Vec<NodeLabels> {
        zones
            .iter()
            .map(|(n, z)| node(n, &[(HOST, n), (ZONE_KEY, z)], true))
            .collect()
    }

    fn zone_and_host(zone_skew: u64) -> Value {
        let mut zone = limit_on(ZONE_KEY, zone_skew);
        zone["labelSelector"] = json!({ "matchLabels": { "app": "web" } });
        let mut host = limit_on(HOST, 1);
        host["labelSelector"] = json!({ "matchLabels": { "app": "web" } });
        json!({ "topologySpreadConstraints": [zone, host] })
    }

    #[test]
    fn a_zone_limit_and_a_node_limit_combine() {
        let nodes = zoned_hosts(&[
            ("w1", "a"),
            ("w2", "a"),
            ("w3", "a"),
            ("w4", "b"),
            ("w5", "c"),
        ]);
        let m = workload("Deployment", "web", 5, zone_and_host(2));
        let found = assess_replica_fit(&[m], &nodes);
        assert_eq!(found.len(), 1, "{found:?}");
        assert_eq!(
            found[0].describe(),
            "Deployment/web@app requests 5 replicas, but its DoNotSchedule spread allows at most \
             2 per zone (topology.kubernetes.io/zone) and 1 per node (kubernetes.io/hostname). \
             Across 3 usable zones (5 usable nodes), at most 4 can be scheduled, leaving 1 \
             Pending. Pending replicas count against its PodDisruptionBudget and can block node \
             drains. This warning does not block deployment. Add nodes in zones that lack \
             capacity, lower the replica count, or set replicasPerDomain to allow more replicas \
             per zone."
        );
        // Four replicas fit both limits, so nothing is reported.
        let m = workload("Deployment", "web", 4, zone_and_host(2));
        assert!(assess_replica_fit(&[m], &nodes).is_empty());
    }

    #[test]
    fn a_combined_overflow_is_reported_once() {
        let nodes = zoned_hosts(&[("w1", "a"), ("w2", "b")]);
        let m = workload("Deployment", "web", 3, zone_and_host(1));
        let found = assess_replica_fit(&[m], &nodes);
        assert_eq!(found.len(), 1, "{found:?}");
        assert!(found[0].host.is_some());
        assert!(
            found[0]
                .describe()
                .contains("at most 2 can be scheduled, leaving 1 Pending")
        );
    }
    #[test]
    fn one_node_refuses_a_build_that_leaves_multi_node_unset() {
        let one = [node("solo", &[(HOST, "solo")], true)];
        let text = single_node_refusal("home", true, &one).expect("refusal");
        assert!(text.starts_with("[K0073] Cluster 'home'"), "{text}");
        assert!(text.contains("(solo)"), "{text}");
        assert!(
            text.contains("set `cluster.capabilities.multiNode = false;`"),
            "{text}"
        );
        // Declared either way, Kix goes on.
        assert_eq!(single_node_refusal("home", false, &one), None);
        // A cordon does not add a node.
        let mut cordoned = one.clone();
        cordoned[0].unschedulable = true;
        assert!(single_node_refusal("home", true, &cordoned).is_some());
        // A control-plane node pods cannot use does not count.
        let with_control_plane = [
            node("cp", &[(HOST, "cp")], false),
            node("w1", &[(HOST, "w1")], true),
        ];
        assert!(single_node_refusal("home", true, &with_control_plane).is_some());
        let two = [
            node("w1", &[(HOST, "w1")], true),
            node("w2", &[(HOST, "w2")], true),
        ];
        assert_eq!(single_node_refusal("home", true, &two), None);
        // A node that is not ready still counts.
        let mut not_ready = two.clone();
        not_ready[1]
            .taints
            .push(taint("node.kubernetes.io/not-ready", None, "NoExecute"));
        assert_eq!(single_node_refusal("home", true, &not_ready), None);
        // With no node pods can use, the deploy fails for another reason.
        assert_eq!(
            single_node_refusal("home", true, &[node("cp", &[(HOST, "cp")], false)]),
            None
        );
    }

    #[test]
    fn the_fit_warning_names_multi_node_false_on_one_node() {
        let one = [node("solo", &[(HOST, "solo")], true)];
        let m = workload("Deployment", "web", 3, host_spread(1, true));
        let found = assess_replica_fit(&[m], &one);
        assert_eq!(found.len(), 1, "{found:?}");
        assert!(
            found[0]
                .describe()
                .ends_with("On a single-node cluster, set `cluster.capabilities.multiNode = false;` so all replicas can run on that node."),
            "{}",
            found[0].describe()
        );
        let two = [
            node("w1", &[(HOST, "w1")], true),
            node("w2", &[(HOST, "w2")], true),
        ];
        let m = workload("Deployment", "web", 3, host_spread(1, true));
        let found = assess_replica_fit(&[m], &two);
        assert!(!found[0].describe().contains("multiNode"), "{found:?}");
    }

    #[test]
    fn an_autoscaled_workload_is_fitted_at_its_autoscalers_maximum() {
        let nodes = [
            node("w1", &[(HOST, "w1")], true),
            node("w2", &[(HOST, "w2")], true),
        ];
        let mut web = workload("Deployment", "web", 0, host_spread(1, true));
        web["spec"].as_object_mut().unwrap().remove("replicas");
        let scaler = |kind: &str, max: Value| {
            let mut s = json!({
                "kind": kind,
                "metadata": { "name": "web-scaler", "namespace": "app" },
                "spec": { "scaleTargetRef": { "kind": "Deployment", "name": "web" } }
            });
            s["spec"]
                .as_object_mut()
                .unwrap()
                .extend(max.as_object().unwrap().clone());
            s
        };
        let hpa = scaler("HorizontalPodAutoscaler", json!({ "maxReplicas": 4 }));
        let found = assess_replica_fit(&[web.clone(), hpa], &nodes);
        assert_eq!(found.len(), 1, "{found:?}");
        assert!(
            found[0].describe().starts_with(
                "Deployment/web@app may scale to 4 replicas (the maximum of \
                 HorizontalPodAutoscaler/web-scaler), but its DoNotSchedule spread allows at \
                 most 1 per node"
            ),
            "{}",
            found[0].describe()
        );
        assert_eq!(found[0].replicas, 4);
        let keda = scaler("ScaledObject", json!({ "maxReplicaCount": 3 }));
        assert_eq!(
            assess_replica_fit(&[web.clone(), keda], &nodes)[0].replicas,
            3
        );
        let http = scaler(
            "HTTPScaledObject",
            json!({ "replicas": { "min": 1, "max": 5 } }),
        );
        assert_eq!(
            assess_replica_fit(&[web.clone(), http], &nodes)[0].replicas,
            5
        );
        // A maximum the nodes hold, an autoscaler in another namespace, or
        // none at all gives no warning.
        let fits = scaler("HorizontalPodAutoscaler", json!({ "maxReplicas": 2 }));
        assert!(assess_replica_fit(&[web.clone(), fits], &nodes).is_empty());
        let mut elsewhere = scaler("HorizontalPodAutoscaler", json!({ "maxReplicas": 9 }));
        elsewhere["metadata"]["namespace"] = json!("other");
        assert!(assess_replica_fit(&[web.clone(), elsewhere], &nodes).is_empty());
        assert!(assess_replica_fit(&[web], &nodes).is_empty());
    }
}
