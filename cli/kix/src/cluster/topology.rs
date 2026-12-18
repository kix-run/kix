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

use std::collections::{BTreeMap, BTreeSet};

use k8s_openapi::api::core::v1::{Node, Taint};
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
}

impl ReplicaOverflow {
    fn capacity(&self) -> u64 {
        self.max_skew * self.domains
    }

    /// Format a one-line summary naming the workload, the limit for each
    /// domain, and how many replicas cannot be placed.
    pub fn describe(&self) -> String {
        let (one, many, on) = domain_noun(&self.key);
        let pending = self.replicas - self.capacity();
        if self.enforced {
            let (domains, hold) = if self.domains == 1 {
                (one, "holds")
            } else {
                (many, "hold")
            };
            format!(
                "{} requests {} replicas, but its DoNotSchedule spread allows at most {} {on} \
                 each {one} ({}). The {} {domains} its pods can use {hold} at most {}, so \
                 {pending} will stay Pending. Pending replicas count against its \
                 PodDisruptionBudget and can block draining nodes that run its other pods. Kix \
                 does not block the deploy. Add {many}, lower the replica count, or set \
                 replicasPerDomain to allow more replicas per {one}.",
                self.workload,
                self.replicas,
                self.max_skew,
                self.key,
                self.domains,
                self.capacity(),
            )
        } else {
            let domains = if self.domains == 1 { one } else { many };
            format!(
                "{} requests {} replicas with a DoNotSchedule spread on {}, but its pods can use \
                 only {} {domains}, so more than {} will run {on} the same {one}. Because the \
                 constraint does not set minDomains above the {one} count, a node drain can also \
                 place an evicted replica {on} a surviving {one} alongside another replica, where \
                 it stays. Kix does not block the deploy. Add {many}, lower the replica count, or \
                 remove custom topologySpreadConstraints so Kix derives spread from the \
                 availability level.",
                self.workload, self.replicas, self.key, self.domains, self.max_skew,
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
        // A workload without spec.replicas is scaled by an autoscaler, so
        // its replica count is not known before deploy.
        let Some(replicas) = m.pointer("/spec/replicas").and_then(Value::as_u64) else {
            continue;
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
        for c in pod
            .get("topologySpreadConstraints")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            if c.get("whenUnsatisfiable").and_then(Value::as_str) != Some("DoNotSchedule") {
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
            // With no domain at all, every replica stays Pending for a
            // reason other than the replica count. The label check reports
            // a key that no node carries.
            if domains == 0 || replicas <= max_skew * domains {
                continue;
            }
            found.push(ReplicaOverflow {
                workload: workload_name(m),
                replicas,
                key: key.to_string(),
                max_skew,
                domains,
                enforced: c
                    .get("minDomains")
                    .and_then(Value::as_u64)
                    .is_some_and(|min| min > domains),
            });
        }
    }
    found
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
             1 on each node (kubernetes.io/hostname). The 3 nodes its pods can use hold at most \
             3, so 2 will stay Pending. Pending replicas count against its PodDisruptionBudget \
             and can block draining nodes that run its other pods. Kix does not block the deploy. \
             Add nodes, lower the replica count, or set replicasPerDomain to allow more replicas \
             per node."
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
                "maxSkew": 1, "minDomains": 2147483647
            }] }),
        );
        let found = assess_replica_fit(&[m], &nodes);
        assert_eq!(found.len(), 1);
        assert!(
            found[0]
                .describe()
                .contains("allows at most 1 in each zone (topology.kubernetes.io/zone). The 2 zones its pods can use hold at most 2, so 1 will stay Pending"),
            "{}",
            found[0].describe()
        );
    }
}
