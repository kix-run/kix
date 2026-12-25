//! Declared and kind-specific readiness evaluation.

use chrono::{DateTime, Utc};
use kube::{
    api::{Api, DynamicObject},
    client::Client,
};
use serde_json::Value;

use crate::manifest::keys;
use crate::manifest::kinds::{self, GroupKind};

/// Return true when every object of `kind` is ready as soon as it exists, so
/// no readiness check needs to read it. Kix's own kinds count in any group,
/// because records under a retired domain are Kix's too. A Service is not
/// such a kind, because a `LoadBalancer` Service waits for its address; see
/// [`is_immediate`].
///
/// `declared` says whether the object has a `kix.run/readiness` rule this
/// version reads. An Ingress with a rule waits for it. An Ingress without one
/// is immediate, because many ingress controllers never write its status.
pub fn is_immediate_kind(kind: GroupKind<'_>, declared: bool) -> bool {
    if kind == kinds::INGRESS {
        return !declared;
    }
    matches!(
        kind,
        kinds::CONFIG_MAP
            | kinds::SECRET
            | kinds::SERVICE_ACCOUNT
            | kinds::NAMESPACE
            | kinds::CLUSTER_ROLE
            | kinds::CLUSTER_ROLE_BINDING
            | kinds::ROLE
            | kinds::ROLE_BINDING
            | kinds::NETWORK_POLICY
            | kinds::LIMIT_RANGE
            | kinds::RESOURCE_QUOTA
            | kinds::POD_DISRUPTION_BUDGET
            | kinds::HORIZONTAL_POD_AUTOSCALER
            | kinds::SERVICE_MONITOR
            | kinds::PRIORITY_CLASS
            | kinds::STORAGE_CLASS
    ) || crate::manifest::lifecycle::is_kix_internal_kind(kind)
}

/// Return true when the object of `kind` whose manifest or live state is
/// `data` is ready as soon as it exists: an object of an immediate kind
/// ([`is_immediate_kind`]), or a Service of any type but `LoadBalancer`.
pub fn is_immediate(kind: GroupKind<'_>, data: &Value, declared: bool) -> bool {
    is_immediate_kind(kind, declared) || (kind == kinds::SERVICE && !is_load_balancer(data))
}

fn is_load_balancer(service: &Value) -> bool {
    service.pointer("/spec/type").and_then(Value::as_str) == Some("LoadBalancer")
}

/// Return true when the load balancer of a Service or an Ingress has given it
/// an address in `status.loadBalancer.ingress`.
pub(super) fn has_address(data: &Value) -> bool {
    is_present(data.pointer("/status/loadBalancer/ingress"))
}

/// Return true when the value exists and is not null, an empty string, an
/// empty list, or an empty object.
fn is_present(value: Option<&Value>) -> bool {
    match value {
        None | Some(Value::Null) => false,
        Some(Value::String(s)) => !s.is_empty(),
        Some(Value::Array(items)) => !items.is_empty(),
        Some(Value::Object(fields)) => !fields.is_empty(),
        Some(Value::Bool(_) | Value::Number(_)) => true,
    }
}

/// Return true when a Service is ready. A `LoadBalancer` Service is ready once
/// its load balancer has given it an address in `status.loadBalancer.ingress`.
/// Until then clients outside the cluster cannot reach it. A cluster whose
/// definition says it has no load balancer refuses such a Service at build
/// time, so a deploy waits only where one is expected.
fn check_service_ready(data: &Value) -> bool {
    !is_load_balancer(data) || has_address(data)
}

/// Readiness convention declared by the CRD-owning package and stamped on the
/// CR in the `kix.run/readiness` annotation: the rule that means ready, and
/// the states that mean the resource will not become ready until its spec
/// changes.
///
/// The JSON carries the ready rule at the top level, in one of the
/// [`ReadyRule`] shapes, and four optional keys:
///
/// * `"failed"`, a list of [`FailedRule`] entries: `{"condition": {"type":
///   "Valid", "status": "False", "reason": "<optional>"}}`,
///   `{"anyCondition": {"path": "/status/ancestors", "type": "Accepted",
///   "status": "False", "reason": "<optional>"}, "hint": "<optional>"}`, or
///   `{"path": "/status/phase", "equals": "Failed"}`.
/// * `"observedGeneration"`, the JSON pointer of the status field that holds
///   the generation the controller has acted on, or `false` when the kind
///   reports none ([`GenerationField`]).
/// * `"pendingRestart"`, one [`PendingRestartRule`].
/// * `"dependentsWaitFor": "existence"`, for a kind whose controller judges a
///   resource only once an object that depends on it exists
///   ([`dependents_wait_for_existence`]).
///
/// Annotations written before these keys existed parse with the defaults, and
/// an older CLI reads only the keys it knows.
pub(super) struct DeclaredReadiness {
    pub ready: ReadyRule,
    pub failed: Vec<FailedRule>,
    pub generation: GenerationField,
    pub pending_restart: Option<PendingRestartRule>,
}

/// Where a custom resource's status reports the generation its controller
/// has acted on. The Kubernetes API conventions name the field
/// `status.observedGeneration`. Some controllers give it another meaning,
/// such as KubeVirt, whose VirtualMachine reports there the generation its
/// running instance started from.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) enum GenerationField {
    /// `status.observedGeneration`, which many operators never write. While
    /// it is absent no generation guard applies.
    #[default]
    Default,
    /// The JSON pointer a package declared. The package says the controller
    /// writes it, so while it is absent the controller has not acted on the
    /// spec yet.
    Declared(String),
    /// The kind reports no generation, so no status counts as stale.
    None,
}

/// What a custom resource's status says about the generation its controller
/// has acted on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Observed<'a> {
    /// The status reports this generation.
    At(i64),
    /// The status reports no generation, and none is expected.
    Unreported,
    /// The declared field at this pointer holds no generation yet.
    Missing(&'a str),
}

/// A state in which the controller has accepted the current spec and the
/// running workload still runs the previous one until it restarts. It has the
/// `condition` and `path` shapes of a [`FailedRule`]: a condition that matches on type and
/// status, and on reason when one is declared, or the scalar at `path`. `hint`
/// says how to restart the workload, and `message` lists the JSON pointers
/// whose values the report quotes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct PendingRestartRule {
    pub state: PendingState,
    pub hint: Option<String>,
    pub message: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum PendingState {
    Condition {
        condition_type: String,
        status: String,
        reason: Option<String>,
    },
    Path {
        path: String,
        equals: String,
    },
}

/// The rule that means a custom resource is ready.
///
/// * `{"path": "/status/...", "equals": "<value>"}` is ready when the string,
///   boolean, or number at `path` formats to `equals` (`true` matches `"true"`,
///   `3` matches `"3"`, and `1.0` matches `"1.0"`), and the
///   [`GenerationField`] has reached `metadata.generation` (see
///   [`generation_observed`] for an absent field).
/// * `{"path": "/status/...", "notEquals": "<value>"}` is ready when the value
///   at `path` is absent or does not match `notEquals` under the same
///   generation guard. This is used when status is written only by a consumer
///   that may not exist.
/// * `{"path": "/status/...", "present": true}` is ready when `path` holds a
///   value that is not null, an empty string, an empty list, or an empty
///   object, under the same generation guard.
/// * `{"condition": {"type": "<Type>", "status": "True"}}` is ready when
///   `status.conditions` contains a matching entry whose `observedGeneration`
///   (or the declared [`GenerationField`] if the condition omits its own) has
///   reached `metadata.generation`. If neither generation field is present, no
///   generation guard applies.
/// * `{"everyCondition": {"path": "/status/ancestors", "type": "<Type>",
///   "status": "True"}}` is ready when `path` holds a list with at least one
///   entry, and the `conditions` of every entry contain a matching condition
///   under the generation guard of the `condition` form. A Gateway API policy
///   has such a list in `status.ancestors`.
pub(super) enum ReadyRule {
    Path {
        path: String,
        equals: String,
    },
    PathNot {
        path: String,
        not_equals: String,
    },
    Present {
        path: String,
    },
    Condition {
        condition_type: String,
        status: String,
    },
    EveryCondition {
        list: String,
        condition_type: String,
        status: String,
    },
}

/// A state the controller does not leave on its own. A condition entry
/// matches on type and status, and on reason when one is declared. An
/// `anyCondition` entry matches in the same way when the `conditions` of at
/// least one entry of the list at `path` hold the condition. A path entry
/// matches the scalar at `path` by its text, as [`ReadyRule::Path`] does.
/// `hint` says what to do next, written by the package. It replaces the
/// message's generic next step.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) enum FailedRule {
    Condition {
        condition_type: String,
        status: String,
        reason: Option<String>,
    },
    AnyCondition {
        list: String,
        condition_type: String,
        status: String,
        reason: Option<String>,
        hint: Option<String>,
    },
    Path {
        path: String,
        equals: String,
        /// The state is the controller's verdict on the spec, so the message
        /// says to change the object. Otherwise it is a runtime outcome (a
        /// failed backup, a lost claim).
        rejected: bool,
        hint: Option<String>,
        /// JSON pointers whose values the message quotes.
        message: Vec<String>,
    },
}

/// The `kix.run/readiness` annotation on `obj`, as written, if Kix wrote
/// `obj`.
///
/// Operators copy a custom resource's annotations onto the objects they make
/// from it, such as a StatefulSet and its Pods. The rule names a status that
/// only the custom resource has, so it never holds on a copy. An object that
/// no `managedFields` entry says Kix wrote is a copy: it has no declared rule,
/// and the rule for its kind judges it.
pub fn declared_rule(obj: &DynamicObject) -> Option<&str> {
    let entries = obj.metadata.managed_fields.as_deref().unwrap_or_default();
    if !crate::cluster::fieldsv1::written_by_kix(entries) {
        return None;
    }
    keys::get_meta(obj.metadata.annotations.as_ref()?, keys::READINESS)
}

/// Parse a well-formed `kix.run/readiness` annotation.
///
/// Ignore malformed annotations and fall back to kind-based readiness so
/// manifests produced by a different library version still work. A custom
/// resource with no recognized readiness rule uses `check_generic_ready`, which
/// treats an empty status as ready. A `failed` entry that does not parse is
/// dropped on its own, so a shape this CLI does not know can only make the
/// deploy wait longer, never fail it. A malformed `pendingRestart` is dropped
/// in the same way. A malformed `observedGeneration` makes the whole
/// annotation unreadable, as a malformed ready rule does, because reading
/// another field than the package named could take a stale status as current.
pub(super) fn declared_readiness(obj: &DynamicObject) -> Option<DeclaredReadiness> {
    parse_readiness(declared_rule(obj)?)
}

/// Return true when a live object has a `kix.run/readiness` rule that Kix
/// wrote and this version reads.
pub fn has_declared_readiness(obj: &DynamicObject) -> bool {
    declared_readiness(obj).is_some()
}

/// Return true when a manifest has a `kix.run/readiness` rule this version
/// reads.
pub fn manifest_declares_readiness(manifest: &Value) -> bool {
    keys::get(manifest, keys::READINESS)
        .and_then(parse_readiness)
        .is_some()
}

/// Return true when what depends on the object of `manifest` waits only until
/// the object is applied. A Gateway API policy is such an object: its
/// controller writes no status until the Gateway it targets exists, and the
/// Gateway depends on the policy so that it never serves without it. Any other
/// value of the key counts as absent, so the dependents wait until the object
/// is ready.
pub fn dependents_wait_for_existence(manifest: &Value) -> bool {
    let Some(rule) = keys::get(manifest, keys::READINESS) else {
        return false;
    };
    parse_readiness(rule).is_some()
        && serde_json::from_str::<Value>(rule)
            .is_ok_and(|v| v["dependentsWaitFor"].as_str() == Some("existence"))
}

fn parse_readiness(raw: &str) -> Option<DeclaredReadiness> {
    let v: Value = serde_json::from_str(raw).ok()?;
    let ready = parse_ready_rule(&v)?;
    let failed = v
        .get("failed")
        .and_then(Value::as_array)
        .map(|entries| entries.iter().filter_map(parse_failed_rule).collect())
        .unwrap_or_default();
    let generation = match v.get("observedGeneration") {
        None | Some(Value::Null) => GenerationField::Default,
        Some(Value::Bool(false)) => GenerationField::None,
        Some(Value::String(pointer)) if pointer.starts_with('/') => {
            GenerationField::Declared(pointer.clone())
        }
        Some(_) => return None,
    };
    let pending_restart = v.get("pendingRestart").and_then(parse_pending_restart);
    Some(DeclaredReadiness {
        ready,
        failed,
        generation,
        pending_restart,
    })
}

fn parse_ready_rule(v: &Value) -> Option<ReadyRule> {
    if let Some(condition) = v.get("condition") {
        return Some(ReadyRule::Condition {
            condition_type: condition.get("type")?.as_str()?.to_string(),
            status: condition.get("status")?.as_str()?.to_string(),
        });
    }
    if let Some(condition) = v.get("everyCondition") {
        return Some(ReadyRule::EveryCondition {
            list: list_pointer(condition)?,
            condition_type: condition.get("type")?.as_str()?.to_string(),
            status: condition.get("status")?.as_str()?.to_string(),
        });
    }
    let path = v.get("path")?.as_str()?.to_string();
    if let Some(not_equals) = v.get("notEquals") {
        return Some(ReadyRule::PathNot {
            path,
            not_equals: not_equals.as_str()?.to_string(),
        });
    }
    if v.get("present") == Some(&Value::Bool(true)) {
        return Some(ReadyRule::Present { path });
    }
    Some(ReadyRule::Path {
        path,
        equals: v.get("equals")?.as_str()?.to_string(),
    })
}

fn parse_failed_rule(v: &Value) -> Option<FailedRule> {
    if let Some(condition) = v.get("condition") {
        let (condition_type, status, reason) = parse_condition(condition)?;
        return Some(FailedRule::Condition {
            condition_type,
            status,
            reason,
        });
    }
    if let Some(condition) = v.get("anyCondition") {
        let (condition_type, status, reason) = parse_condition(condition)?;
        return Some(FailedRule::AnyCondition {
            list: list_pointer(condition)?,
            condition_type,
            status,
            reason,
            hint: optional_string(v, "hint")?,
        });
    }
    Some(FailedRule::Path {
        path: v.get("path")?.as_str()?.to_string(),
        equals: v.get("equals")?.as_str()?.to_string(),
        rejected: v.get("rejected").and_then(Value::as_bool).unwrap_or(false),
        hint: optional_string(v, "hint")?,
        message: message_pointers(v)?,
    })
}

fn parse_pending_restart(v: &Value) -> Option<PendingRestartRule> {
    let state = match v.get("condition") {
        Some(condition) => {
            let (condition_type, status, reason) = parse_condition(condition)?;
            PendingState::Condition {
                condition_type,
                status,
                reason,
            }
        }
        None => PendingState::Path {
            path: v.get("path")?.as_str()?.to_string(),
            equals: v.get("equals")?.as_str()?.to_string(),
        },
    };
    Some(PendingRestartRule {
        state,
        hint: optional_string(v, "hint")?,
        message: message_pointers(v)?,
    })
}

/// Parse a `{"type", "status", "reason"?}` condition match.
fn parse_condition(condition: &Value) -> Option<(String, String, Option<String>)> {
    Some((
        condition.get("type")?.as_str()?.to_string(),
        condition.get("status")?.as_str()?.to_string(),
        optional_string(condition, "reason")?,
    ))
}

/// Read the `path` key of a condition match: the JSON pointer of the list
/// whose entries hold the conditions.
fn list_pointer(condition: &Value) -> Option<String> {
    let pointer = condition.get("path")?.as_str()?;
    pointer.starts_with('/').then(|| pointer.to_string())
}

/// Read an optional string key. The outer `None` means the key holds
/// something other than a string or null.
fn optional_string(v: &Value, key: &str) -> Option<Option<String>> {
    match v.get(key) {
        None | Some(Value::Null) => Some(None),
        Some(Value::String(s)) => Some(Some(s.clone())),
        Some(_) => None,
    }
}

/// Read the `message` key: one JSON pointer or a list of them.
fn message_pointers(v: &Value) -> Option<Vec<String>> {
    match v.get("message") {
        None | Some(Value::Null) => Some(Vec::new()),
        Some(Value::String(pointer)) => Some(vec![pointer.clone()]),
        Some(Value::Array(pointers)) => pointers
            .iter()
            .map(|p| p.as_str().map(str::to_string))
            .collect(),
        Some(_) => None,
    }
}

/// A declared failure state the live object currently reports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct DeclaredFailure {
    /// The message `kix deploy` prints when the failure ends the wait.
    pub message: String,
    /// Whether the status that reports the failure is known to describe the
    /// current spec: the condition's `observedGeneration` (or the declared
    /// [`GenerationField`]) has reached `metadata.generation`, or the
    /// condition's `lastTransitionTime` is later than this deploy's apply of
    /// the object. When the status carries neither, the caller decides after
    /// the failure has held for a grace period, because the status may still
    /// be the controller's verdict on the spec a just-finished apply replaced.
    pub confirmed: bool,
}

/// Return the first declared failure state the object reports for its
/// current spec, or `None`. `applied_at` is when this deploy changed the
/// object, or `None` when it left the object as it was. A match whose status
/// is known to describe an older spec is not reported: its generation is
/// behind `metadata.generation`, or its condition last changed before the
/// apply. The controller has not judged this spec yet.
pub(super) fn declared_failure(
    obj: &DynamicObject,
    kind: GroupKind<'_>,
    applied_at: Option<DateTime<Utc>>,
) -> Option<DeclaredFailure> {
    let declared = declared_readiness(obj)?;
    let field = &declared.generation;
    let generation = obj.metadata.generation;
    let data = &obj.data;
    declared.failed.iter().find_map(|rule| match rule {
        FailedRule::Condition {
            condition_type,
            status,
            reason,
        } => {
            let c = find_state(
                status_conditions(data),
                condition_type,
                status,
                reason.as_deref(),
            )?;
            condition_failure(obj, kind, field, c, None, applied_at)
        }
        FailedRule::AnyCondition {
            list,
            condition_type,
            status,
            reason,
            hint,
        } => entries_at(data, list).iter().find_map(|entry| {
            let c = find_state(
                entry.get("conditions"),
                condition_type,
                status,
                reason.as_deref(),
            )?;
            condition_failure(obj, kind, field, c, hint.as_deref(), applied_at)
        }),
        FailedRule::Path {
            path,
            equals,
            rejected,
            hint,
            message,
        } => {
            let text = data.pointer(path).and_then(scalar_text)?;
            if text != *equals {
                return None;
            }
            let observed = observed_generation(data, field, None);
            if !generation_observed(generation, observed) {
                return None;
            }
            let reported = format!("{}={text}", dotted_path(path));
            let quoted = quoted_status(data, message);
            let message = if *rejected {
                let detail = quoted.map(|q| format!(": {q}"));
                rejected_message(kind.kind, &reported, detail.as_deref(), hint.as_deref())
            } else {
                outcome_message(&reported, quoted.as_deref(), hint.as_deref())
            };
            Some(DeclaredFailure {
                message,
                confirmed: generation_known(generation, observed),
            })
        }
    })
}

/// Return the failure that the matched condition `c` reports, or `None` when
/// it is known to describe an older spec, as for [`declared_failure`].
fn condition_failure(
    obj: &DynamicObject,
    kind: GroupKind<'_>,
    field: &GenerationField,
    c: &Value,
    hint: Option<&str>,
    applied_at: Option<DateTime<Utc>>,
) -> Option<DeclaredFailure> {
    let generation = obj.metadata.generation;
    let observed = observed_generation(&obj.data, field, Some(c));
    if !generation_observed(generation, observed) {
        return None;
    }
    let confirmed = if generation_known(generation, observed) {
        true
    } else {
        match (transition_time(c), applied_at) {
            (Some(transitioned), Some(applied)) if transitioned < applied => return None,
            (Some(_), _) => true,
            (None, _) => false,
        }
    };
    let text = |key: &str| c.get(key).and_then(Value::as_str).unwrap_or("?");
    let reported = reported_condition(text("type"), text("status"), condition_reason(c));
    let detail = condition_message(c).map(|m| format!(": {m}"));
    Some(DeclaredFailure {
        message: rejected_message(kind.kind, &reported, detail.as_deref(), hint),
        confirmed,
    })
}

/// Format a matched condition as `<Type>=<Status> (<reason>)`.
fn reported_condition(condition_type: &str, status: &str, reason: Option<&str>) -> String {
    match reason {
        Some(r) if !r.is_empty() => format!("{condition_type}={status} ({r})"),
        _ => format!("{condition_type}={status}"),
    }
}

/// Return a condition's `message` without its closing period, or `None` when
/// it is absent or empty.
fn condition_message(condition: &Value) -> Option<&str> {
    condition
        .get("message")
        .and_then(Value::as_str)
        .map(|m| m.trim_end_matches('.'))
        .filter(|m| !m.is_empty())
}

/// Return the report for a declared pending-restart state the object is in,
/// or `None`. The caller asks only once the ready rule holds. `applied_at` is
/// when this deploy changed the object, as for [`declared_failure`]. A match
/// is not reported when its status is known to describe an older spec: its
/// generation is behind `metadata.generation`, or, with no generation, its
/// condition last changed before the apply. The controller has not judged
/// this spec yet, so the state may belong to the spec the apply replaced.
pub(super) fn declared_pending_restart(
    obj: &DynamicObject,
    applied_at: Option<DateTime<Utc>>,
) -> Option<String> {
    let declared = declared_readiness(obj)?;
    let rule = declared.pending_restart?;
    let data = &obj.data;
    let (reported, condition) = match &rule.state {
        PendingState::Condition {
            condition_type,
            status,
            reason,
        } => {
            let c = find_state(
                status_conditions(data),
                condition_type,
                status,
                reason.as_deref(),
            )?;
            let reported = reported_condition(condition_type, status, condition_reason(c));
            (reported, Some(c))
        }
        PendingState::Path { path, equals } => {
            let text = data.pointer(path).and_then(scalar_text)?;
            if text != *equals {
                return None;
            }
            (format!("{}={text}", dotted_path(path)), None)
        }
    };
    let generation = obj.metadata.generation;
    let observed = observed_generation(data, &declared.generation, condition);
    if !generation_observed(generation, observed) {
        return None;
    }
    if !generation_known(generation, observed)
        && let (Some(transitioned), Some(applied)) =
            (condition.and_then(transition_time), applied_at)
        && transitioned < applied
    {
        return None;
    }
    let quoted = match condition {
        Some(c) => condition_message(c).map(str::to_string),
        None => quoted_status(data, &rule.message),
    };
    Some(pending_restart_message(
        &reported,
        quoted.as_deref(),
        rule.hint.as_deref(),
    ))
}

/// Build the report for a resource that is ready and runs its previous spec:
/// the state the controller reported, its message, and the package's hint or
/// a generic next step.
fn pending_restart_message(reported: &str, quoted: Option<&str>, hint: Option<&str>) -> String {
    let quoted = quoted.map(|q| format!(" ({q})")).unwrap_or_default();
    let next = hint.unwrap_or("Restart it to apply the change.");
    format!(
        "its controller set {reported}{quoted}, so the running workload keeps the previous spec until it restarts. {next}"
    )
}

/// Return a condition's `lastTransitionTime`, rounded up to the next whole
/// second. Controllers write the field with second precision, so a transition
/// in the same second as the apply counts as after it.
fn transition_time(condition: &Value) -> Option<DateTime<Utc>> {
    let raw = condition.get("lastTransitionTime")?.as_str()?;
    let parsed = DateTime::parse_from_rfc3339(raw).ok()?.with_timezone(&Utc);
    Some(parsed + chrono::Duration::seconds(1))
}

/// Build the message for a state that is the controller's verdict on the
/// spec: what it reported, that it will not fix itself, and the package's
/// hint, or else that the object has to change.
fn rejected_message(
    kind: &str,
    reported: &str,
    detail: Option<&str>,
    hint: Option<&str>,
) -> String {
    let detail = detail.unwrap_or_default();
    let next = hint.map_or_else(
        || {
            format!(
                "Change this {kind} in the package or cluster definition that creates it, then deploy again."
            )
        },
        str::to_string,
    );
    format!(
        "its controller rejected it with {reported}{detail}. This will not fix itself, so Kix stopped waiting. {next}"
    )
}

/// Build the message for a runtime outcome the controller does not leave on
/// its own, ending with the package's hint or a generic next step.
fn outcome_message(reported: &str, quoted: Option<&str>, hint: Option<&str>) -> String {
    let quoted = quoted.map(|q| format!(" ({q})")).unwrap_or_default();
    let next = hint.unwrap_or("Find the cause in the object's status, fix it, then deploy again.");
    format!(
        "its controller set {reported}{quoted}, a state it does not leave on its own, so Kix stopped waiting. {next}"
    )
}

/// Join the values at the declared `message` pointers: a string as is, a list
/// of strings by "; ", another scalar by its JSON text. Absent or empty values
/// are skipped.
fn quoted_status(data: &Value, pointers: &[String]) -> Option<String> {
    let parts: Vec<String> = pointers
        .iter()
        .filter_map(|p| data.pointer(p))
        .filter_map(|v| match v {
            Value::Array(items) => {
                let texts: Vec<String> = items.iter().filter_map(scalar_text).collect();
                (!texts.is_empty()).then(|| texts.join("; "))
            }
            other => scalar_text(other),
        })
        .map(|t| t.trim_end_matches('.').to_string())
        .filter(|t| !t.is_empty())
        .collect();
    (!parts.is_empty()).then(|| parts.join("; "))
}

/// Render a JSON pointer such as `/status/phase` as `status.phase`.
fn dotted_path(path: &str) -> String {
    path.trim_start_matches('/').replace('/', ".")
}

/// Return `true` when both `metadata.generation` and the observed generation
/// are present, so a comparison between them means something.
fn generation_known(generation: Option<i64>, observed: Observed<'_>) -> bool {
    generation.is_some() && matches!(observed, Observed::At(_))
}

/// How long a declared failure must hold before it ends the wait on an object
/// whose status carries neither an `observedGeneration` nor a
/// `lastTransitionTime` (a phase field). Right after an apply such a status
/// may still be the controller's verdict on the previous spec.
pub(super) const DECLARED_FAILURE_GRACE: std::time::Duration = std::time::Duration::from_secs(10);

/// Track a declared failure across polls and decide when it is final.
#[derive(Debug, Default)]
pub(super) struct FailureWatch {
    held_since: Option<(String, tokio::time::Instant)>,
}

impl FailureWatch {
    /// Record what this poll saw and return the failure message once it is
    /// final: at once when `confirmed`, otherwise after the same failure has
    /// held for [`DECLARED_FAILURE_GRACE`]. A poll without the failure, or
    /// with a different one, restarts the grace period.
    pub(super) fn observe(
        &mut self,
        failure: Option<DeclaredFailure>,
        now: tokio::time::Instant,
    ) -> Option<String> {
        let Some(failure) = failure else {
            self.held_since = None;
            return None;
        };
        if failure.confirmed {
            return Some(failure.message);
        }
        match &self.held_since {
            Some((message, since)) if *message == failure.message => {
                (now.duration_since(*since) >= DECLARED_FAILURE_GRACE).then_some(failure.message)
            }
            _ => {
                self.held_since = Some((failure.message, now));
                None
            }
        }
    }
}

/// Format a scalar JSON status value (string, boolean, or number) as text for
/// readiness comparison, returning `None` for non-scalar JSON values.
fn scalar_text(v: &Value) -> Option<String> {
    match v {
        Value::String(s) => Some(s.clone()),
        Value::Bool(b) => Some(b.to_string()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}

/// Check whether a single resource is ready based on its kind or declared
/// readiness rule. An object being deleted is never ready.
pub fn check_readiness(obj: &DynamicObject, kind: GroupKind<'_>) -> bool {
    if obj.metadata.deletion_timestamp.is_some() {
        return false;
    }
    if is_immediate_kind(kind, has_declared_readiness(obj)) {
        return true;
    }

    // A CRD-owning package declares its kinds' readiness convention on the CRD
    // builder, and Kix stamps it on every CR built through the typed chain as
    // the `kix.run/readiness` annotation. `kix.expose` stamps it on an Ingress
    // whose load balancer runs outside the cluster. The match below covers only kinds
    // whose readiness the Kubernetes API defines directly.
    if let Some(rule) = declared_readiness(obj) {
        let field = &rule.generation;
        let generation = obj.metadata.generation;
        return match rule.ready {
            ReadyRule::Path { path, equals } => {
                generation_observed(generation, observed_generation(&obj.data, field, None))
                    && obj
                        .data
                        .pointer(&path)
                        .and_then(scalar_text)
                        .is_some_and(|t| t == equals)
            }
            ReadyRule::PathNot { path, not_equals } => {
                generation_observed(generation, observed_generation(&obj.data, field, None))
                    && obj
                        .data
                        .pointer(&path)
                        .and_then(scalar_text)
                        .is_none_or(|t| t != not_equals)
            }
            ReadyRule::Present { path } => {
                generation_observed(generation, observed_generation(&obj.data, field, None))
                    && is_present(obj.data.pointer(&path))
            }
            ReadyRule::Condition {
                condition_type,
                status,
            } => find_condition(&obj.data, &condition_type).is_some_and(|c| {
                c.get("status").and_then(Value::as_str) == Some(status.as_str())
                    && generation_observed(
                        generation,
                        observed_generation(&obj.data, field, Some(c)),
                    )
            }),
            ReadyRule::EveryCondition {
                list,
                condition_type,
                status,
            } => {
                let entries = entries_at(&obj.data, &list);
                !entries.is_empty()
                    && entries
                        .iter()
                        .all(|entry| entry_ready(obj, field, entry, &condition_type, &status))
            }
        };
    }

    match kind {
        kinds::DEPLOYMENT | kinds::STATEFUL_SET => check_deployment_ready(
            obj.metadata.generation,
            &obj.data,
            kind == kinds::DEPLOYMENT,
        ),
        kinds::DAEMON_SET => check_daemonset_ready(obj.metadata.generation, &obj.data),
        kinds::JOB => check_job_ready(&obj.data),
        kinds::PERSISTENT_VOLUME_CLAIM => check_pvc_ready(&obj.data),
        kinds::CUSTOM_RESOURCE_DEFINITION => check_crd_ready(&obj.data),
        kinds::SERVICE => check_service_ready(&obj.data),
        _ => check_generic_ready(&obj.data),
    }
}

/// Return `true` if a Deployment or StatefulSet has `observedGeneration >=
/// generation`, both `availableReplicas` and `updatedReplicas` have reached
/// `spec.replicas`, and, for a Deployment (`no_old_pods`), no pod of an
/// older revision is left.
///
/// A pod is available once it has been ready for `spec.minReadySeconds`.
/// With no `minReadySeconds`, a pod with no readiness or startup probe is
/// available as soon as its containers start, so a container that crashes a
/// moment later can still be counted.
///
/// `availableReplicas` counts pods of every revision. While a rollout is
/// stuck, a pod of the old revision can still be available next to an
/// updated pod that never starts, and the first two counts are then both
/// met. A Deployment's `status.replicas` leaves out terminating pods, so the
/// extra rule cannot hold it back during a scale-down. A StatefulSet counts
/// terminating pods there, so the rule does not apply to it.
fn check_deployment_ready(generation: Option<i64>, data: &Value, no_old_pods: bool) -> bool {
    // kube-rs stores generation in DynamicObject.metadata outside `data`.
    // Compare observedGeneration with this typed metadata field to reject
    // status left over from a previous generation.
    let generation = generation.unwrap_or(0);
    let observed = data
        .pointer("/status/observedGeneration")
        .and_then(Value::as_i64)
        .unwrap_or(-1);

    if observed < generation {
        return false;
    }

    let desired = data
        .pointer("/spec/replicas")
        .and_then(Value::as_i64)
        .unwrap_or(1);
    let available = data
        .pointer("/status/availableReplicas")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let updated = data
        .pointer("/status/updatedReplicas")
        .and_then(Value::as_i64)
        .unwrap_or(0);

    let total = data
        .pointer("/status/replicas")
        .and_then(Value::as_i64)
        .unwrap_or(0);

    available >= desired && updated >= desired && (!no_old_pods || total <= updated)
}

/// Return `true` if a DaemonSet has `observedGeneration >= generation` and its
/// scheduled pods are available and updated. A pod is available once it has
/// been ready for `spec.minReadySeconds`, as for [`check_deployment_ready`].
///
/// For an `OnDelete` DaemonSet, `updatedNumberScheduled` is not required
/// because the controller replaces pods only when they are deleted manually;
/// [`daemonset_pending_restart`] reports how many pods still use the previous
/// template.
///
/// A DaemonSet whose node selector matches no nodes has
/// `desiredNumberScheduled: 0` once observed by the controller and is
/// considered complete. The `observedGeneration` check prevents a newly created
/// DaemonSet with no status from passing before the controller observes it.
fn check_daemonset_ready(generation: Option<i64>, data: &Value) -> bool {
    let generation = generation.unwrap_or(0);
    let observed = data
        .pointer("/status/observedGeneration")
        .and_then(Value::as_i64)
        .unwrap_or(-1);

    if observed < generation {
        return false;
    }

    let desired = data
        .pointer("/status/desiredNumberScheduled")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let available = data
        .pointer("/status/numberAvailable")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    if is_on_delete(data) {
        return available >= desired;
    }

    let updated = data
        .pointer("/status/updatedNumberScheduled")
        .and_then(Value::as_i64)
        .unwrap_or(0);

    available >= desired && updated >= desired
}

/// Return how many pods of a Deployment, StatefulSet, or DaemonSet its
/// controller counts as available.
fn available_pods(data: &Value, kind: GroupKind<'_>) -> i64 {
    let field = if kind == kinds::DAEMON_SET {
        "/status/numberAvailable"
    } else {
        "/status/availableReplicas"
    };
    data.pointer(field).and_then(Value::as_i64).unwrap_or(0)
}

/// Return how many pods of a Deployment, StatefulSet, or DaemonSet are ready
/// but not yet available. Both counts include pods of every revision.
pub(super) fn pods_awaiting_availability(data: &Value, kind: GroupKind<'_>) -> i64 {
    let ready_field = if kind == kinds::DAEMON_SET {
        "/status/numberReady"
    } else {
        "/status/readyReplicas"
    };
    let ready = data
        .pointer(ready_field)
        .and_then(Value::as_i64)
        .unwrap_or(0);
    (ready - available_pods(data, kind)).max(0)
}

/// Return `, <n> ready pods not yet available (minReadySeconds: <s>)` for a
/// workload that sets `spec.minReadySeconds` and has pods that are ready but
/// not yet available, and an empty string otherwise. The ready count alone
/// would not explain why such a workload still waits.
pub(super) fn availability_note(data: &Value, kind: GroupKind<'_>) -> String {
    let min_ready = data
        .pointer("/spec/minReadySeconds")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    match pods_awaiting_availability(data, kind) {
        n if min_ready <= 0 || n <= 0 => String::new(),
        1 => format!(", 1 ready pod not yet available (minReadySeconds: {min_ready})"),
        n => format!(", {n} ready pods not yet available (minReadySeconds: {min_ready})"),
    }
}

fn is_on_delete(data: &Value) -> bool {
    data.pointer("/spec/updateStrategy/type")
        .and_then(Value::as_str)
        == Some("OnDelete")
}

/// Return the number of pods in an `OnDelete` DaemonSet that still run a
/// previous pod template, or `None` when all pods are updated or the DaemonSet
/// uses `RollingUpdate`.
pub(crate) fn daemonset_pending_restart(data: &Value) -> Option<i64> {
    if !is_on_delete(data) {
        return None;
    }
    let desired = data
        .pointer("/status/desiredNumberScheduled")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let updated = data
        .pointer("/status/updatedNumberScheduled")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let stale = desired - updated;
    (stale > 0).then_some(stale)
}

/// Return `true` if a Job has `status.succeeded >= 1`.
pub(crate) fn check_job_ready(data: &Value) -> bool {
    let succeeded = data
        .pointer("/status/succeeded")
        .and_then(Value::as_i64)
        .unwrap_or(0);
    succeeded >= 1
}

/// Return `true` if the named StorageClass uses `WaitForFirstConsumer` binding mode.
pub(super) async fn is_wait_for_first_consumer(client: &Client, sc_name: &str) -> bool {
    use kube::discovery::ApiResource;

    let ar = ApiResource {
        group: "storage.k8s.io".into(),
        version: "v1".into(),
        api_version: "storage.k8s.io/v1".into(),
        kind: "StorageClass".into(),
        plural: "storageclasses".into(),
    };
    let api: Api<DynamicObject> = Api::all_with(client.clone(), &ar);
    match api.get(sc_name).await {
        Ok(sc) => sc
            .data
            .pointer("/volumeBindingMode")
            .and_then(Value::as_str)
            .is_some_and(|m| m == "WaitForFirstConsumer"),
        Err(_) => false,
    }
}

/// Return `true` if a PersistentVolumeClaim has `status.phase == "Bound"`.
fn check_pvc_ready(data: &Value) -> bool {
    data.pointer("/status/phase")
        .and_then(Value::as_str)
        .is_some_and(|p| p == "Bound")
}

/// Return `true` if a CustomResourceDefinition has condition `Established=True`.
pub(super) fn check_crd_ready(data: &Value) -> bool {
    has_condition(data, "Established", "True")
}

/// Return the version names in a CRD's `spec.versions` that have `served: true`.
pub(crate) fn served_crd_versions(data: &Value) -> Vec<String> {
    data.pointer("/spec/versions")
        .and_then(Value::as_array)
        .map(|versions| {
            versions
                .iter()
                .filter(|v| v.get("served").and_then(Value::as_bool) == Some(true))
                .filter_map(|v| v.get("name").and_then(Value::as_str).map(String::from))
                .collect()
        })
        .unwrap_or_default()
}

/// Return the entries in `wanted` that the CRD does not serve, preserving the
/// order in `wanted`.
pub(super) fn unserved_crd_versions(data: &Value, wanted: &[String]) -> Vec<String> {
    let served = served_crd_versions(data);
    wanted
        .iter()
        .filter(|v| !served.contains(v))
        .cloned()
        .collect()
}

/// Check `.status.conditions` for `Ready=True` or `Available=True` on a generic
/// custom resource, treating an absent or empty conditions list as ready.
fn check_generic_ready(data: &Value) -> bool {
    if let Some(conditions) = data.pointer("/status/conditions").and_then(Value::as_array) {
        if conditions.is_empty() {
            return true;
        }
        let has_ready = conditions.iter().any(|c| {
            let ctype = c.get("type").and_then(Value::as_str).unwrap_or("");
            let status = c.get("status").and_then(Value::as_str).unwrap_or("");
            (ctype == "Ready" || ctype == "Available") && status == "True"
        });
        return has_ready;
    }
    true
}

/// Return the entry in `status.conditions` whose `type` matches `condition_type`.
fn find_condition<'a>(data: &'a Value, condition_type: &str) -> Option<&'a Value> {
    conditions_of_type(status_conditions(data), condition_type).next()
}

fn status_conditions(data: &Value) -> Option<&Value> {
    data.pointer("/status/conditions")
}

/// Return the entries of the list at the JSON pointer `list`, or none when
/// the status has no list there.
fn entries_at<'a>(data: &'a Value, list: &str) -> &'a [Value] {
    data.pointer(list)
        .and_then(Value::as_array)
        .map(Vec::as_slice)
        .unwrap_or_default()
}

/// Return true when the conditions of `entry` say `condition_type=status` for
/// the current spec of `obj`.
fn entry_ready(
    obj: &DynamicObject,
    field: &GenerationField,
    entry: &Value,
    condition_type: &str,
    status: &str,
) -> bool {
    conditions_of_type(entry.get("conditions"), condition_type)
        .next()
        .is_some_and(|c| {
            c.get("status").and_then(Value::as_str) == Some(status)
                && generation_observed(
                    obj.metadata.generation,
                    observed_generation(&obj.data, field, Some(c)),
                )
        })
}

/// Return the entry in `conditions` with this type and status, and with
/// `reason` when one is given. Some controllers write several conditions of one
/// type, each with a reason of its own, so every entry is compared.
fn find_state<'a>(
    conditions: Option<&'a Value>,
    condition_type: &str,
    status: &str,
    reason: Option<&str>,
) -> Option<&'a Value> {
    conditions_of_type(conditions, condition_type).find(|c| {
        c.get("status").and_then(Value::as_str) == Some(status)
            && reason.is_none_or(|r| condition_reason(c) == Some(r))
    })
}

fn conditions_of_type<'a>(
    conditions: Option<&'a Value>,
    condition_type: &str,
) -> impl Iterator<Item = &'a Value> {
    conditions
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter(move |c| c.get("type").and_then(Value::as_str) == Some(condition_type))
}

fn condition_reason(condition: &Value) -> Option<&str> {
    condition.get("reason").and_then(Value::as_str)
}

/// Return `true` if `observed` has reached the object's `metadata.generation`.
/// An object without `metadata.generation`, or a status that reports no
/// generation and need not, imposes no wait. A declared field that is still
/// absent does.
fn generation_observed(generation: Option<i64>, observed: Observed<'_>) -> bool {
    match (generation, observed) {
        (Some(generation), Observed::At(observed)) => observed >= generation,
        (Some(_), Observed::Missing(_)) => false,
        _ => true,
    }
}

/// Return what a custom resource's status says about the generation its
/// controller has acted on, to compare with `metadata.generation`. A matched
/// `condition`'s own `observedGeneration` comes first, then the declared
/// `field`.
fn observed_generation<'a>(
    data: &Value,
    field: &'a GenerationField,
    condition: Option<&Value>,
) -> Observed<'a> {
    if let Some(own) = condition
        .and_then(|c| c.get("observedGeneration"))
        .and_then(Value::as_i64)
    {
        return Observed::At(own);
    }
    match field {
        GenerationField::Default => data
            .pointer("/status/observedGeneration")
            .and_then(Value::as_i64)
            .map_or(Observed::Unreported, Observed::At),
        GenerationField::Declared(pointer) => data
            .pointer(pointer)
            .and_then(Value::as_i64)
            .map_or(Observed::Missing(pointer), Observed::At),
        GenerationField::None => Observed::Unreported,
    }
}

/// Return the generation that `obj`'s status reports: in the field its
/// declared readiness names, or in `status.observedGeneration` for an object
/// with no declaration.
pub(super) fn status_observed_generation(obj: &DynamicObject) -> Option<i64> {
    let field = declared_readiness(obj)
        .map(|rule| rule.generation)
        .unwrap_or_default();
    match observed_generation(&obj.data, &field, None) {
        Observed::At(generation) => Some(generation),
        Observed::Unreported | Observed::Missing(_) => None,
    }
}

/// Format the suffix appended to a readiness message when the status
/// predates `generation`, or when the declared generation field is absent.
fn stale_note(generation: Option<i64>, observed: Observed<'_>) -> String {
    match (generation, observed) {
        (Some(generation), Observed::At(observed)) if observed < generation => {
            format!(", observed generation {observed} of {generation}")
        }
        (Some(_), Observed::Missing(pointer)) => format!(", no {} yet", dotted_path(pointer)),
        _ => String::new(),
    }
}

/// Describe what the condition `c` of type `condition_type` reports now, for
/// an object that waits for another state.
fn current_condition(
    obj: &DynamicObject,
    field: &GenerationField,
    c: Option<&Value>,
    condition_type: &str,
) -> String {
    let Some(c) = c else {
        return format!("no {condition_type} condition yet");
    };
    let actual = c.get("status").and_then(Value::as_str).unwrap_or("?");
    let stale = stale_note(
        obj.metadata.generation,
        observed_generation(&obj.data, field, Some(c)),
    );
    match c.get("message").and_then(Value::as_str) {
        Some(msg) if !msg.is_empty() => format!("{condition_type}={actual} ({msg}){stale}"),
        _ => format!("{condition_type}={actual}{stale}"),
    }
}

fn has_condition(data: &Value, condition_type: &str, expected_status: &str) -> bool {
    find_condition(data, condition_type)
        .and_then(|c| c.get("status"))
        .and_then(Value::as_str)
        == Some(expected_status)
}

/// Build a human-readable message about why a resource isn't ready, which
/// starts with the resource's kind and name.
pub(super) fn readiness_message(obj: &DynamicObject, kind: GroupKind<'_>) -> String {
    let name = obj.metadata.name.as_deref().unwrap_or("unknown");
    format!("{}/{name}: {}", kind.kind, not_ready_reason(obj, kind))
}

/// Return why `obj` is not ready, or the state it is in, in a few words such
/// as `0/1 ready, 0/1 updated`. `kix status` shows it beside the object's
/// name, and a deploy that waits for the object shows it in
/// [`readiness_message`].
pub fn not_ready_reason(obj: &DynamicObject, kind: GroupKind<'_>) -> String {
    if let Some(reason) = super::deletion_reason(obj) {
        return reason;
    }
    if let Some(rule) = declared_readiness(obj) {
        let field = &rule.generation;
        let generation = obj.metadata.generation;
        return match rule.ready {
            ReadyRule::Path { path, equals } => {
                // Distinguish an absent path from a value of a type declared
                // readiness does not compare (null, objects, lists).
                let current = match obj.data.pointer(&path) {
                    None => "<absent>".to_string(),
                    Some(Value::String(v)) => format!("\"{v}\""),
                    Some(v @ (Value::Bool(_) | Value::Number(_))) => v.to_string(),
                    Some(other) => {
                        format!(
                            "{other} (declared readiness compares only strings, booleans, and numbers)"
                        )
                    }
                };
                let stale = stale_note(generation, observed_generation(&obj.data, field, None));
                format!("declared readiness {path}=\"{equals}\", currently {current}{stale}")
            }
            ReadyRule::PathNot { path, not_equals } => {
                let current = match obj.data.pointer(&path) {
                    None => "<absent>".to_string(),
                    Some(v) => v.to_string(),
                };
                let stale = stale_note(generation, observed_generation(&obj.data, field, None));
                format!("declared readiness {path}!=\"{not_equals}\", currently {current}{stale}")
            }
            ReadyRule::Present { path } => {
                let stale = stale_note(generation, observed_generation(&obj.data, field, None));
                let state = if is_present(obj.data.pointer(&path)) {
                    "is set"
                } else {
                    "is not set yet"
                };
                format!("{} {state}{stale}", dotted_path(&path))
            }
            ReadyRule::Condition {
                condition_type,
                status,
            } => {
                let c = find_condition(&obj.data, &condition_type);
                let current = current_condition(obj, field, c, &condition_type);
                format!(
                    "declared readiness condition {condition_type}={status}, currently {current}"
                )
            }
            ReadyRule::EveryCondition {
                list,
                condition_type,
                status,
            } => {
                let entries = entries_at(&obj.data, &list);
                let list = dotted_path(&list);
                let waiting = entries
                    .iter()
                    .position(|e| !entry_ready(obj, field, e, &condition_type, &status));
                let current = match waiting {
                    None if entries.is_empty() => format!("{list} has no entries yet"),
                    None => "every entry has it".to_string(),
                    Some(i) => {
                        let c = conditions_of_type(entries[i].get("conditions"), &condition_type)
                            .next();
                        format!(
                            "entry {} of {} has {}",
                            i + 1,
                            entries.len(),
                            current_condition(obj, field, c, &condition_type)
                        )
                    }
                };
                format!(
                    "declared readiness condition {condition_type}={status} in every entry of {list}, currently {current}"
                )
            }
        };
    }
    match kind {
        kinds::DEPLOYMENT | kinds::STATEFUL_SET => {
            let desired = obj
                .data
                .pointer("/spec/replicas")
                .and_then(Value::as_i64)
                .unwrap_or(1);
            let ready = obj
                .data
                .pointer("/status/readyReplicas")
                .and_then(Value::as_i64)
                .unwrap_or(0);
            let updated = obj
                .data
                .pointer("/status/updatedReplicas")
                .and_then(Value::as_i64)
                .unwrap_or(0);
            let old = obj
                .data
                .pointer("/status/replicas")
                .and_then(Value::as_i64)
                .unwrap_or(0)
                - updated;
            // A Deployment's `readyReplicas` counts the pods of every
            // revision, so while old pods run it says nothing about the
            // updated ones.
            match old {
                1 if kind == kinds::DEPLOYMENT => format!(
                    "{updated}/{desired} updated, 1 old pod still running, {ready} ready including the old pod"
                ),
                n if n > 1 && kind == kinds::DEPLOYMENT => format!(
                    "{updated}/{desired} updated, {n} old pods still running, {ready} ready including the old pods"
                ),
                _ => format!(
                    "{ready}/{desired} ready{}, {updated}/{desired} updated",
                    availability_note(&obj.data, kind)
                ),
            }
        }
        kinds::DAEMON_SET => {
            let desired = obj
                .data
                .pointer("/status/desiredNumberScheduled")
                .and_then(Value::as_i64)
                .unwrap_or(0);
            let ready = obj
                .data
                .pointer("/status/numberReady")
                .and_then(Value::as_i64)
                .unwrap_or(0);
            format!(
                "{ready}/{desired} ready{}",
                availability_note(&obj.data, kind)
            )
        }
        kinds::JOB => {
            let succeeded = obj
                .data
                .pointer("/status/succeeded")
                .and_then(Value::as_i64)
                .unwrap_or(0);
            format!("{succeeded} succeeded")
        }
        kinds::PERSISTENT_VOLUME_CLAIM => {
            let phase = obj
                .data
                .pointer("/status/phase")
                .and_then(Value::as_str)
                .unwrap_or("Unknown");
            format!("phase {phase}")
        }
        kinds::SERVICE => match obj
            .data
            .pointer("/spec/loadBalancerClass")
            .and_then(Value::as_str)
        {
            Some(class) => format!(
                "no load balancer address in status.loadBalancer.ingress yet; requires a controller for spec.loadBalancerClass \"{class}\""
            ),
            None => "no load balancer address in status.loadBalancer.ingress yet".to_string(),
        },
        _ => {
            // Show condition types when a generic custom resource has neither
            // Ready nor Available, so the missing readiness convention is visible.
            let seen: Vec<String> = obj
                .data
                .pointer("/status/conditions")
                .and_then(Value::as_array)
                .map(|conds| {
                    conds
                        .iter()
                        .filter_map(|c| {
                            let t = c.get("type").and_then(Value::as_str)?;
                            let st = c.get("status").and_then(Value::as_str).unwrap_or("?");
                            Some(format!("{t}={st}"))
                        })
                        .collect()
                })
                .unwrap_or_default();
            if seen.is_empty() {
                "not ready".to_string()
            } else {
                format!(
                    "no Ready or Available condition (conditions: {seen}). The package that defines {kind} can declare how Kix should read its readiness.",
                    seen = seen.join(", "),
                    kind = kind.kind
                )
            }
        }
    }
}
