use super::*;
use crate::manifest::keys;
use kube::api::ObjectMeta;
use serde_json::json;

fn make_obj(data: Value) -> DynamicObject {
    DynamicObject {
        metadata: ObjectMeta {
            name: Some("test".into()),
            ..Default::default()
        },
        types: None,
        data,
    }
}

/// Build the live-object shape with generation in the typed ObjectMeta.
fn make_obj_gen(generation: i64, data: Value) -> DynamicObject {
    DynamicObject {
        metadata: ObjectMeta {
            name: Some("test".into()),
            generation: Some(generation),
            ..Default::default()
        },
        types: None,
        data,
    }
}

/// Build a `DynamicObject` with a `kix.run/readiness` annotation, written
/// by Kix.
fn make_annotated_obj(annotation: &str, data: Value) -> DynamicObject {
    written_by(
        crate::cluster::field_manager::LEGACY,
        make_copied_obj(annotation, data),
    )
}

/// Build a `DynamicObject` with a `kix.run/readiness` annotation and no
/// `managedFields`, as an operator's copy of a Kix object reads before
/// [`written_by`] names the operator.
fn make_copied_obj(annotation: &str, data: Value) -> DynamicObject {
    let mut annotations = std::collections::BTreeMap::new();
    annotations.insert(keys::READINESS.to_string(), annotation.to_string());
    DynamicObject {
        metadata: ObjectMeta {
            name: Some("test".into()),
            annotations: Some(annotations),
            ..Default::default()
        },
        types: None,
        data,
    }
}

/// Give `obj` one `managedFields` entry, by `manager`.
fn written_by(manager: &str, mut obj: DynamicObject) -> DynamicObject {
    obj.metadata.managed_fields = Some(vec![
        k8s_openapi::apimachinery::pkg::apis::meta::v1::ManagedFieldsEntry {
            manager: Some(manager.into()),
            operation: Some("Apply".into()),
            ..Default::default()
        },
    ]);
    obj
}

const VM_RULE: &str = r#"{"path":"/status/updateStatus","equals":"operational"}"#;

#[test]
fn declared_readiness_parses_valid_annotation() {
    let obj = make_annotated_obj(VM_RULE, json!({}));
    match declared_readiness(&obj).expect("should parse").ready {
        ReadyRule::Path { path, equals } => {
            assert_eq!(path, "/status/updateStatus");
            assert_eq!(equals, "operational");
        }
        _ => panic!("parsed as another form"),
    }
}

const VM_CHILD_RULE: &str = r#"{"path":"/status/updateStatus","notEquals":"failed"}"#;

// A VMServiceScrape gets updateStatus only from a VMAgent that selects
// it: absent with no consumer, `failed` when the consumer rejects it.
#[test]
fn declared_not_equals_readiness_accepts_absent_and_refuses_the_value() {
    match declared_readiness(&make_annotated_obj(VM_CHILD_RULE, json!({})))
        .expect("should parse")
        .ready
    {
        ReadyRule::PathNot { path, not_equals } => {
            assert_eq!(path, "/status/updateStatus");
            assert_eq!(not_equals, "failed");
        }
        _ => panic!("parsed as another form"),
    }

    let unclaimed = make_annotated_obj(VM_CHILD_RULE, json!({}));
    assert!(check_readiness(&unclaimed, gk("VMServiceScrape")));
    let applied = make_annotated_obj(
        VM_CHILD_RULE,
        json!({"status": {"updateStatus": "operational"}}),
    );
    assert!(check_readiness(&applied, gk("VMServiceScrape")));

    let failed = make_annotated_obj(VM_CHILD_RULE, json!({"status": {"updateStatus": "failed"}}));
    assert!(!check_readiness(&failed, gk("VMServiceScrape")));
    let msg = readiness_message(&failed, gk("VMServiceScrape"));
    assert!(
        msg.contains(r#"declared readiness /status/updateStatus!="failed", currently "failed""#),
        "got: {msg}"
    );

    // The generation guard applies as for `equals`.
    let stale = with_generation(
        make_annotated_obj(
            VM_CHILD_RULE,
            json!({"status": {"updateStatus": "operational", "observedGeneration": 1}}),
        ),
        2,
    );
    assert!(!check_readiness(&stale, gk("VMServiceScrape")));

    // A non-string notEquals is malformed and ignored.
    let bad = make_annotated_obj(r#"{"path":"/status/x","notEquals":true}"#, json!({}));
    assert!(declared_readiness(&bad).is_none());
}

#[test]
fn declared_readiness_ignores_malformed_annotations() {
    for bad in [
        "not json",
        r#"{"path":"/status/x"}"#,               // missing equals
        r#"{"equals":"ok"}"#,                    // missing path
        r#"{"path":42,"equals":"ok"}"#,          // non-string path
        r#"{"path":"/status/x","equals":true}"#, // non-string equals
    ] {
        let obj = make_annotated_obj(bad, json!({}));
        assert!(declared_readiness(&obj).is_none(), "should reject: {bad}");
    }
    // No annotation at all.
    assert!(declared_readiness(&make_obj(json!({}))).is_none());
}

#[test]
fn declared_readiness_gates_check_readiness() {
    let ready = make_annotated_obj(VM_RULE, json!({"status": {"updateStatus": "operational"}}));
    assert!(check_readiness(&ready, gk("VMCluster")));

    let expanding = make_annotated_obj(VM_RULE, json!({"status": {"updateStatus": "expanding"}}));
    assert!(!check_readiness(&expanding, gk("VMCluster")));

    // No status yet: declared readiness waits (unlike generic ready-on-empty).
    let fresh = make_annotated_obj(VM_RULE, json!({}));
    assert!(!check_readiness(&fresh, gk("VMCluster")));
}

// The rule the experimental/mayastor package declares on a DiskPool. The
// operator writes PoolReady=False when it loses the pool's node and does not
// write it back once the pool is Online again, so the rule reads pool_status.
const DISKPOOL_RULE: &str =
    r#"{"path":"/status/pool_status","equals":"Online","observedGeneration":false}"#;

#[test]
fn diskpool_readiness_follows_pool_status_not_the_stale_condition() {
    let stale_condition = json!([{
        "type": "PoolReady",
        "status": "False",
        "reason": "NodeIsOffline",
        "observedGeneration": 1,
    }]);
    let online = with_generation(
        make_annotated_obj(
            DISKPOOL_RULE,
            json!({"status": {
                "cr_state": "Created",
                "pool_status": "Online",
                "conditions": stale_condition,
            }}),
        ),
        2,
    );
    assert!(check_readiness(&online, gk("DiskPool")));

    for status in ["Offline", "Degraded", "Faulted", "Unknown"] {
        let pool = make_annotated_obj(
            DISKPOOL_RULE,
            json!({"status": {"cr_state": "Created", "pool_status": status}}),
        );
        assert!(
            !check_readiness(&pool, gk("DiskPool")),
            "{status} pool is ready"
        );
    }

    let creating = make_annotated_obj(DISKPOOL_RULE, json!({"status": {"cr_state": "Creating"}}));
    assert!(!check_readiness(&creating, gk("DiskPool")));

    let fresh = make_annotated_obj(DISKPOOL_RULE, json!({}));
    assert!(!check_readiness(&fresh, gk("DiskPool")));
}

const CONDITION_RULE: &str = r#"{"condition":{"type":"Bootstrapped","status":"True"}}"#;

#[test]
fn declared_condition_parses() {
    let obj = make_annotated_obj(CONDITION_RULE, json!({}));
    match declared_readiness(&obj).expect("should parse").ready {
        ReadyRule::Condition {
            condition_type,
            status,
        } => {
            assert_eq!(condition_type, "Bootstrapped");
            assert_eq!(status, "True");
        }
        _ => panic!("parsed as a path form"),
    }
    for bad in [
        r#"{"condition":{"type":"Bootstrapped"}}"#, // missing status
        r#"{"condition":{"status":"True"}}"#,       // missing type
        r#"{"condition":"Bootstrapped"}"#,          // not an object
    ] {
        let obj = make_annotated_obj(bad, json!({}));
        assert!(declared_readiness(&obj).is_none(), "should reject: {bad}");
    }
}

#[test]
fn declared_condition_gates_check_readiness() {
    let ready = make_annotated_obj(
        CONDITION_RULE,
        json!({"status": {"conditions": [{"type": "Bootstrapped", "status": "True"}]}}),
    );
    assert!(check_readiness(&ready, gk("SGCluster")));

    let pending = make_annotated_obj(
        CONDITION_RULE,
        json!({"status": {"conditions": [{"type": "Bootstrapped", "status": "False"}]}}),
    );
    assert!(!check_readiness(&pending, gk("SGCluster")));

    // A generic Ready=True does not satisfy a declared condition.
    let other = make_annotated_obj(
        CONDITION_RULE,
        json!({"status": {"conditions": [{"type": "Ready", "status": "True"}]}}),
    );
    assert!(!check_readiness(&other, gk("SGCluster")));

    // No status yet: declared readiness waits.
    let fresh = make_annotated_obj(CONDITION_RULE, json!({}));
    assert!(!check_readiness(&fresh, gk("SGCluster")));
}

#[test]
fn declared_condition_message_shapes() {
    let rule = r#"{"condition":{"type":"Valid","status":"True"}}"#;
    let invalid = make_annotated_obj(
        rule,
        json!({"status": {"conditions": [
            {"type": "Valid", "status": "False", "message": "bad selector"}
        ]}}),
    );
    let msg = readiness_message(&invalid, gk("CiliumNetworkPolicy"));
    assert!(
        msg.contains(
            "declared readiness condition Valid=True, currently Valid=False (bad selector)"
        ),
        "got: {msg}"
    );

    let absent = make_annotated_obj(rule, json!({}));
    let msg = readiness_message(&absent, gk("CiliumNetworkPolicy"));
    assert!(msg.contains("no Valid condition yet"), "got: {msg}");
}

#[test]
fn malformed_annotation_falls_through_to_kind_rules() {
    // Malformed annotations fall through for version compatibility. The CR
    // then uses check_generic_ready, which reads only Ready and Available.
    let no_status = make_annotated_obj("not json", json!({}));
    assert!(check_readiness(&no_status, gk("VMCluster")));

    let pending = make_annotated_obj(
        "not json",
        json!({"status": {"conditions": [{"type": "Ready", "status": "False"}]}}),
    );
    assert!(!check_readiness(&pending, gk("VMCluster")));
}

// A boolean or number at the path matches by its JSON text, as
// CloudNativePG's Database reports `status.applied` as a JSON boolean.
#[test]
fn declared_readiness_matches_scalars_by_text() {
    let applied = r#"{"path":"/status/applied","equals":"true"}"#;
    let ready = make_annotated_obj(applied, json!({"status": {"applied": true}}));
    assert!(check_readiness(&ready, gk("Database")));

    let failed = make_annotated_obj(applied, json!({"status": {"applied": false}}));
    assert!(!check_readiness(&failed, gk("Database")));
    let msg = readiness_message(&failed, gk("Database"));
    assert!(
        msg.contains(r#"declared readiness /status/applied="true", currently false"#),
        "got: {msg}"
    );

    let replicas = r#"{"path":"/status/replicas","equals":"3"}"#;
    let three = make_annotated_obj(replicas, json!({"status": {"replicas": 3}}));
    assert!(check_readiness(&three, gk("VMCluster")));
    let two = make_annotated_obj(replicas, json!({"status": {"replicas": 2}}));
    assert!(!check_readiness(&two, gk("VMCluster")));

    // A string still compares as a string.
    let text = make_annotated_obj(applied, json!({"status": {"applied": "true"}}));
    assert!(check_readiness(&text, gk("Database")));

    // A missing path is not ready.
    let fresh = make_annotated_obj(applied, json!({"status": {}}));
    assert!(!check_readiness(&fresh, gk("Database")));
    assert!(readiness_message(&fresh, gk("Database")).contains("<absent>"));
}

fn with_generation(mut obj: DynamicObject, generation: i64) -> DynamicObject {
    obj.metadata.generation = Some(generation);
    obj
}

// A path rule waits until status.observedGeneration reaches
// metadata.generation, so a status left from the previous spec is not
// taken as ready; without status.observedGeneration there is no guard.
#[test]
fn declared_path_readiness_waits_for_observed_generation() {
    let applied = r#"{"path":"/status/applied","equals":"true"}"#;
    let stale = with_generation(
        make_annotated_obj(
            applied,
            json!({"status": {"applied": true, "observedGeneration": 1}}),
        ),
        2,
    );
    assert!(!check_readiness(&stale, gk("Database")));
    let msg = readiness_message(&stale, gk("Database"));
    assert!(msg.contains("observed generation 1 of 2"), "got: {msg}");

    let current = with_generation(
        make_annotated_obj(
            applied,
            json!({"status": {"applied": true, "observedGeneration": 2}}),
        ),
        2,
    );
    assert!(check_readiness(&current, gk("Database")));
    assert!(!readiness_message(&current, gk("Database")).contains("observed generation"));

    let absent = with_generation(
        make_annotated_obj(applied, json!({"status": {"applied": true}})),
        2,
    );
    assert!(check_readiness(&absent, gk("Database")));
}

// A condition rule waits until the condition's own observedGeneration
// reaches metadata.generation; a condition without one has no guard.
#[test]
fn declared_condition_readiness_waits_for_observed_generation() {
    let rule = r#"{"condition":{"type":"Ready","status":"True"}}"#;
    let condition = |extra: Value| {
        let mut c = json!({"type": "Ready", "status": "True"});
        if let (Some(c), Some(extra)) = (c.as_object_mut(), extra.as_object()) {
            c.extend(extra.clone());
        }
        json!({"status": {"conditions": [c]}})
    };

    let stale = with_generation(
        make_annotated_obj(rule, condition(json!({"observedGeneration": 3}))),
        4,
    );
    assert!(!check_readiness(&stale, gk("Cluster")));
    let msg = readiness_message(&stale, gk("Cluster"));
    assert!(msg.contains("observed generation 3 of 4"), "got: {msg}");

    let current = with_generation(
        make_annotated_obj(rule, condition(json!({"observedGeneration": 4}))),
        4,
    );
    assert!(check_readiness(&current, gk("Cluster")));

    let absent = with_generation(make_annotated_obj(rule, condition(json!({}))), 4);
    assert!(check_readiness(&absent, gk("Cluster")));
}

// A condition without its own observedGeneration falls back to
// status.observedGeneration; the condition's own value wins when present.
#[test]
fn declared_condition_readiness_falls_back_to_status_generation() {
    let rule = r#"{"condition":{"type":"AllReplicasReady","status":"True"}}"#;
    let obj = |condition: Value, observed: i64| {
        with_generation(
            make_annotated_obj(
                rule,
                json!({"status": {"observedGeneration": observed, "conditions": [condition]}}),
            ),
            5,
        )
    };
    let bare = json!({"type": "AllReplicasReady", "status": "True"});

    let stale = obj(bare.clone(), 4);
    assert!(!check_readiness(&stale, gk("RabbitmqCluster")));
    let msg = readiness_message(&stale, gk("RabbitmqCluster"));
    assert!(msg.contains("observed generation 4 of 5"), "got: {msg}");

    assert!(check_readiness(&obj(bare, 5), gk("RabbitmqCluster")));

    let own = json!({"type": "AllReplicasReady", "status": "True", "observedGeneration": 5});
    assert!(check_readiness(&obj(own, 4), gk("RabbitmqCluster")));
}

#[test]
fn declared_readiness_object_never_matches() {
    let rule = r#"{"path":"/status/applied","equals":"true"}"#;
    let obj = make_annotated_obj(rule, json!({"status": {"applied": {"value": true}}}));
    assert!(!check_readiness(&obj, gk("Database")));
    let msg = readiness_message(&obj, gk("Database"));
    assert!(
        msg.contains("only strings, booleans, and numbers"),
        "got: {msg}"
    );
    assert!(!msg.contains("<absent>"), "got: {msg}");
}

#[test]
fn declared_readiness_message_shapes() {
    let waiting = make_annotated_obj(VM_RULE, json!({"status": {"updateStatus": "expanding"}}));
    let msg = readiness_message(&waiting, gk("VMCluster"));
    assert!(
        msg.contains(
            r#"declared readiness /status/updateStatus="operational", currently "expanding""#
        ),
        "got: {msg}"
    );

    let absent = make_annotated_obj(VM_RULE, json!({}));
    let msg = readiness_message(&absent, gk("VMCluster"));
    assert!(msg.contains("<absent>"), "got: {msg}");
}

/// Return `obj` with a deletion timestamp and `finalizers`, as Kubernetes
/// leaves an object whose delete waits for its finalizers.
fn being_deleted(mut obj: DynamicObject, finalizers: &[&str]) -> DynamicObject {
    obj.metadata.deletion_timestamp =
        Some(serde_json::from_value(json!("2026-11-24T15:54:00Z")).unwrap());
    obj.metadata.finalizers = Some(finalizers.iter().map(|f| f.to_string()).collect());
    obj
}

/// An object being deleted is not ready, whatever its status says, and
/// even of a kind that is ready once it exists. The reason names the
/// finalizer it waits for.
#[test]
fn an_object_being_deleted_is_not_ready() {
    let ready = make_obj_gen(
        1,
        json!({
            "spec": {"replicas": 1},
            "status": {"observedGeneration": 1, "readyReplicas": 1, "availableReplicas": 1, "updatedReplicas": 1},
        }),
    );
    assert!(check_readiness(&ready, gk("Deployment")));
    let deleting = being_deleted(ready, &["db.app-db"]);
    assert!(!check_readiness(&deleting, gk("Deployment")));
    assert_eq!(
        not_ready_reason(&deleting, gk("Deployment")),
        "being deleted, waiting for db.app-db"
    );
    let config = being_deleted(make_obj(json!({})), &[]);
    assert!(!check_readiness(&config, gk("ConfigMap")));
    assert_eq!(not_ready_reason(&config, gk("ConfigMap")), "being deleted");
}

#[test]
fn immediate_kinds() {
    for declared in [false, true] {
        for kind in [
            "ConfigMap",
            "Secret",
            "Namespace",
            "ServiceAccount",
            "ClusterRole",
            "ClusterRoleBinding",
            "Role",
            "RoleBinding",
        ] {
            assert!(is_immediate_kind(gk(kind), declared), "{kind}");
        }
        for kind in ["Service", "Deployment", "StatefulSet", "Job"] {
            assert!(!is_immediate_kind(gk(kind), declared), "{kind}");
        }
    }
    assert!(is_immediate_kind(gk("Ingress"), false));
    assert!(!is_immediate_kind(gk("Ingress"), true));
}

const ADDRESS_RULE: &str = r#"{"path":"/status/loadBalancer/ingress","present":true}"#;

#[test]
fn an_ingress_with_a_rule_is_ready_once_it_has_an_address() {
    let ingress = gk("Ingress");
    let pending = make_annotated_obj(ADDRESS_RULE, json!({"status": {"loadBalancer": {}}}));
    assert!(!check_readiness(&pending, ingress));
    assert_eq!(
        readiness_message(&pending, ingress),
        "Ingress/test: status.loadBalancer.ingress is not set yet"
    );
    let served = make_annotated_obj(
        ADDRESS_RULE,
        json!({"status": {"loadBalancer": {"ingress": [{"hostname": "lb.example.com"}]}}}),
    );
    assert!(check_readiness(&served, ingress));
}

/// Many ingress controllers never write the status of an Ingress, so without
/// a rule that Kix wrote and can read, an Ingress is ready as soon as it
/// exists.
#[test]
fn an_ingress_without_a_readable_rule_is_ready_at_once() {
    let status = json!({"status": {"loadBalancer": {}}});
    for ingress in [
        make_obj(status.clone()),
        make_annotated_obj(r#"{"path":"/status/x","later":1}"#, status.clone()),
        written_by("operator", make_copied_obj(ADDRESS_RULE, status)),
    ] {
        assert!(!has_declared_readiness(&ingress));
        assert!(check_readiness(&ingress, gk("Ingress")));
    }
    assert!(!manifest_declares_readiness(&json!({"metadata": {}})));
    assert!(manifest_declares_readiness(
        &json!({"metadata": {"annotations": {keys::READINESS: ADDRESS_RULE}}})
    ));
}

#[test]
fn a_present_rule_refuses_absent_and_empty_values() {
    let rule = r#"{"path":"/status/x","present":true}"#;
    let ready = |status: Value| {
        check_readiness(
            &make_annotated_obj(rule, json!({"status": status})),
            gk("Thing"),
        )
    };
    for empty in [
        json!({}),
        json!({"x": null}),
        json!({"x": ""}),
        json!({"x": []}),
        json!({"x": {}}),
    ] {
        assert!(!ready(empty.clone()), "{empty}");
    }
    for value in [
        json!("a"),
        json!([1]),
        json!({"a": 1}),
        json!(false),
        json!(0),
    ] {
        assert!(ready(json!({"x": value})), "{value}");
    }

    // A status of an older generation does not count.
    let stale = with_generation(
        make_annotated_obj(rule, json!({"status": {"x": "a", "observedGeneration": 1}})),
        2,
    );
    assert!(!check_readiness(&stale, gk("Thing")));

    let not_true = make_annotated_obj(r#"{"path":"/status/x","present":false}"#, json!({}));
    assert!(declared_readiness(&not_true).is_none());
}

fn service(spec: Value, status: Value) -> DynamicObject {
    make_obj(json!({ "spec": spec, "status": status }))
}

/// A ClusterIP or NodePort Service is ready as soon as it exists. A
/// `LoadBalancer` Service is ready once its load balancer has given it an
/// address, because until then nothing outside the cluster can reach it.
#[test]
fn a_load_balancer_service_is_ready_once_it_has_an_address() {
    let cluster_ip = service(json!({"type": "ClusterIP"}), json!({}));
    assert!(is_immediate(gk("Service"), &cluster_ip.data, false));
    assert!(check_readiness(&cluster_ip, gk("Service")));
    let untyped = service(json!({}), json!({}));
    assert!(is_immediate(gk("Service"), &untyped.data, false));

    let pending = service(json!({"type": "LoadBalancer"}), json!({"loadBalancer": {}}));
    assert!(!is_immediate(gk("Service"), &pending.data, false));
    assert!(!check_readiness(&pending, gk("Service")));
    assert!(
        not_ready_reason(&pending, gk("Service")).contains("status.loadBalancer.ingress"),
        "{}",
        not_ready_reason(&pending, gk("Service"))
    );
    let empty = service(
        json!({"type": "LoadBalancer"}),
        json!({"loadBalancer": {"ingress": []}}),
    );
    assert!(!check_readiness(&empty, gk("Service")));

    let served = service(
        json!({"type": "LoadBalancer"}),
        json!({"loadBalancer": {"ingress": [{"ip": "203.0.113.7"}]}}),
    );
    assert!(check_readiness(&served, gk("Service")));
}

#[test]
fn deployment_ready() {
    let obj = make_obj_gen(
        2,
        json!({
            "spec": {"replicas": 3},
            "status": {
                "observedGeneration": 2,
                "readyReplicas": 3,
                "availableReplicas": 3,
                "updatedReplicas": 3,
            }
        }),
    );
    assert!(check_readiness(&obj, gk("Deployment")));
}

/// A custom resource named `Deployment` is not judged by the rules for
/// `apps` Deployments. Its replica counts mean nothing to Kix, and its
/// `Ready` condition does.
#[test]
fn a_custom_kind_named_deployment_reads_its_conditions() {
    let obj = make_obj_gen(
        1,
        json!({
            "spec": {"replicas": 3},
            "status": {
                "observedGeneration": 1,
                "readyReplicas": 3,
                "availableReplicas": 3,
                "updatedReplicas": 3,
                "conditions": [{"type": "Ready", "status": "False"}],
            }
        }),
    );
    assert!(check_readiness(&obj, gk("Deployment")));
    let custom = crate::manifest::kinds::GroupKind::new("example.com", "Deployment");
    assert!(!check_readiness(&obj, custom));
}

#[test]
fn deployment_not_ready_replicas() {
    let obj = make_obj_gen(
        1,
        json!({
            "spec": {"replicas": 3},
            "status": {
                "observedGeneration": 1,
                "readyReplicas": 2,
                "availableReplicas": 2,
                "updatedReplicas": 3,
            }
        }),
    );
    assert!(!check_readiness(&obj, gk("Deployment")));
}

/// A stuck rollout: the old pod is still ready and the updated pod never
/// starts. `availableReplicas` and `updatedReplicas` both reach one, but the
/// Deployment still runs a pod of the old revision.
#[test]
fn deployment_with_a_stuck_rollout_is_not_ready() {
    let stuck = make_obj_gen(
        8,
        json!({
            "spec": {"replicas": 1},
            "status": {
                "observedGeneration": 8,
                "replicas": 2,
                "readyReplicas": 1,
                "availableReplicas": 1,
                "updatedReplicas": 1,
                "unavailableReplicas": 1,
            }
        }),
    );
    assert!(!check_readiness(&stuck, gk("Deployment")));
    let done = make_obj_gen(
        8,
        json!({
            "spec": {"replicas": 1},
            "status": {
                "observedGeneration": 8,
                "replicas": 1,
                "readyReplicas": 1,
                "availableReplicas": 1,
                "updatedReplicas": 1,
            }
        }),
    );
    assert!(check_readiness(&done, gk("Deployment")));
}

/// While old pods run, a Deployment's `readyReplicas` counts them too, so
/// the text does not present it as the ready count of the updated pods.
#[test]
fn a_rollout_with_old_pods_does_not_claim_the_updated_pods_are_ready() {
    let stuck = make_obj_gen(
        3,
        json!({
            "spec": {"replicas": 2},
            "status": {
                "observedGeneration": 3,
                "replicas": 3,
                "readyReplicas": 2,
                "availableReplicas": 2,
                "updatedReplicas": 2,
            }
        }),
    );
    assert_eq!(
        not_ready_reason(&stuck, gk("Deployment")),
        "2/2 updated, 1 old pod still running, 2 ready including the old pod"
    );
    let rolling = make_obj_gen(
        3,
        json!({
            "spec": {"replicas": 2},
            "status": {
                "observedGeneration": 3,
                "replicas": 2,
                "readyReplicas": 1,
                "availableReplicas": 1,
                "updatedReplicas": 2,
            }
        }),
    );
    assert_eq!(
        not_ready_reason(&rolling, gk("Deployment")),
        "1/2 ready, 2/2 updated"
    );
}

/// A StatefulSet counts a terminating pod in `status.replicas`, so a
/// scale-down with a pod still terminating is ready once the pods it keeps
/// are ready and updated.
#[test]
fn statefulset_with_a_terminating_pod_is_ready() {
    let scaling_down = make_obj_gen(
        4,
        json!({
            "spec": {"replicas": 2},
            "status": {
                "observedGeneration": 4,
                "replicas": 3,
                "readyReplicas": 2,
                "availableReplicas": 2,
                "updatedReplicas": 2,
            }
        }),
    );
    assert!(check_readiness(&scaling_down, gk("StatefulSet")));
}

#[test]
fn deployment_stale_status_not_ready() {
    // When an update increments metadata.generation to 2 while status still
    // reports observedGeneration 1, the Deployment must not be considered ready.
    let obj = make_obj_gen(
        2,
        json!({
            "spec": {"replicas": 3},
            "status": {
                "observedGeneration": 1,
                "readyReplicas": 3,
                "availableReplicas": 3,
                "updatedReplicas": 3,
            }
        }),
    );
    assert!(!check_readiness(&obj, gk("Deployment")));
    let ds = make_obj_gen(
        2,
        json!({
            "status": {
                "observedGeneration": 1,
                "desiredNumberScheduled": 3,
                "numberReady": 3,
                "numberAvailable": 3,
                "updatedNumberScheduled": 3,
            }
        }),
    );
    assert!(!check_readiness(&ds, gk("DaemonSet")));
}

fn on_delete_ds(desired: i64, ready: i64, updated: i64) -> DynamicObject {
    make_obj_gen(
        2,
        json!({
            "spec": {"updateStrategy": {"type": "OnDelete"}},
            "status": {
                "observedGeneration": 2,
                "desiredNumberScheduled": desired,
                "numberReady": ready,
                "numberAvailable": ready,
                "updatedNumberScheduled": updated,
            }
        }),
    )
}

#[test]
fn on_delete_daemonset_with_stale_pods_is_ready_and_pending_restart() {
    let ds = on_delete_ds(3, 3, 1);
    assert!(check_readiness(&ds, gk("DaemonSet")));
    assert_eq!(daemonset_pending_restart(&ds.data), Some(2));
}

#[test]
fn on_delete_daemonset_fully_updated_has_no_pending_restart() {
    let ds = on_delete_ds(3, 3, 3);
    assert!(check_readiness(&ds, gk("DaemonSet")));
    assert_eq!(daemonset_pending_restart(&ds.data), None);
}

#[test]
fn on_delete_daemonset_waits_for_ready_pods() {
    let ds = on_delete_ds(3, 2, 1);
    assert!(!check_readiness(&ds, gk("DaemonSet")));
}

#[test]
fn on_delete_daemonset_matching_no_node_is_ready() {
    let ds = on_delete_ds(0, 0, 0);
    assert!(check_readiness(&ds, gk("DaemonSet")));
    assert_eq!(daemonset_pending_restart(&ds.data), None);
}

#[test]
fn rolling_update_daemonset_waits_for_updated_pods() {
    let ds = make_obj_gen(
        2,
        json!({
            "spec": {"updateStrategy": {"type": "RollingUpdate"}},
            "status": {
                "observedGeneration": 2,
                "desiredNumberScheduled": 3,
                "numberReady": 3,
                "numberAvailable": 3,
                "updatedNumberScheduled": 1,
            }
        }),
    );
    assert!(!check_readiness(&ds, gk("DaemonSet")));
    assert_eq!(daemonset_pending_restart(&ds.data), None);
}

#[test]
fn daemonset_matching_no_node_is_ready_once_observed() {
    // io-engine on a cluster with no openebs.io/engine=mayastor node:
    // 0 desired, 0 ready, observed. Complete, not a timeout.
    let ds = make_obj_gen(
        1,
        json!({
            "status": {
                "observedGeneration": 1,
                "desiredNumberScheduled": 0,
                "numberReady": 0,
                "numberAvailable": 0,
                "updatedNumberScheduled": 0,
            }
        }),
    );
    assert!(check_readiness(&ds, gk("DaemonSet")));
    // The same object before the controller has written any status.
    let unobserved = make_obj_gen(1, json!({}));
    assert!(!check_readiness(&unobserved, gk("DaemonSet")));
}

#[test]
fn statefulset_ready() {
    let obj = make_obj_gen(
        1,
        json!({
            "spec": {"replicas": 2},
            "status": {
                "observedGeneration": 1,
                "readyReplicas": 2,
                "availableReplicas": 2,
                "updatedReplicas": 2,
            }
        }),
    );
    assert!(check_readiness(&obj, gk("StatefulSet")));
}

/// A pod with no readiness probe is ready as soon as its containers start.
/// With `minReadySeconds`, the workload waits until its pods have stayed
/// ready that long, which the controller reports as available. The reason
/// shows the available count, because the ready count alone is already met.
#[test]
fn a_workload_with_min_ready_seconds_waits_for_available_pods() {
    let workload = |ready: i64, available: i64| {
        make_obj_gen(
            2,
            json!({
                "spec": {"replicas": 2, "minReadySeconds": 30},
                "status": {
                    "observedGeneration": 2,
                    "replicas": 2,
                    "readyReplicas": ready,
                    "availableReplicas": available,
                    "updatedReplicas": 2,
                }
            }),
        )
    };
    for kind in ["Deployment", "StatefulSet"] {
        let waiting = workload(2, 1);
        assert!(!check_readiness(&waiting, gk(kind)), "{kind}");
        assert_eq!(
            not_ready_reason(&waiting, gk(kind)),
            "2/2 ready, 1 ready pod not yet available (minReadySeconds: 30), 2/2 updated",
            "{kind}"
        );
        // A pod that is not ready yet is not waiting out minReadySeconds.
        assert_eq!(
            not_ready_reason(&workload(1, 1), gk(kind)),
            "1/2 ready, 2/2 updated",
            "{kind}"
        );
        assert!(check_readiness(&workload(2, 2), gk(kind)), "{kind}");
    }
}

/// A Deployment or StatefulSet without `minReadySeconds` also waits for its
/// available count, which can trail the ready count for a moment. The reason
/// shows only the ready count, because the two do not differ for long.
#[test]
fn a_workload_without_min_ready_seconds_waits_for_available_pods() {
    for kind in ["Deployment", "StatefulSet"] {
        let obj = make_obj_gen(
            1,
            json!({
                "spec": {"replicas": 1},
                "status": {
                    "observedGeneration": 1,
                    "replicas": 1,
                    "readyReplicas": 1,
                    "updatedReplicas": 1,
                }
            }),
        );
        assert!(!check_readiness(&obj, gk(kind)), "{kind}");
        assert_eq!(
            not_ready_reason(&obj, gk(kind)),
            "1/1 ready, 1/1 updated",
            "{kind}"
        );
    }
}

/// A DaemonSet waits for `numberAvailable`, with either update strategy.
#[test]
fn a_daemonset_with_min_ready_seconds_waits_for_available_pods() {
    let daemonset = |strategy: &str, available: i64| {
        make_obj_gen(
            2,
            json!({
                "spec": {"minReadySeconds": 10, "updateStrategy": {"type": strategy}},
                "status": {
                    "observedGeneration": 2,
                    "desiredNumberScheduled": 3,
                    "numberReady": 3,
                    "numberAvailable": available,
                    "updatedNumberScheduled": 3,
                }
            }),
        )
    };
    for strategy in ["RollingUpdate", "OnDelete"] {
        let waiting = daemonset(strategy, 2);
        assert!(!check_readiness(&waiting, gk("DaemonSet")), "{strategy}");
        assert_eq!(
            not_ready_reason(&waiting, gk("DaemonSet")),
            "3/3 ready, 1 ready pod not yet available (minReadySeconds: 10)",
            "{strategy}"
        );
        assert!(
            check_readiness(&daemonset(strategy, 3), gk("DaemonSet")),
            "{strategy}"
        );
    }
}

#[test]
fn a_rule_an_operator_copied_does_not_judge_the_copy() {
    let rule = r#"{"path":"/status/status","equals":"Completed"}"#;
    let status = json!({
        "spec": {"replicas": 1},
        "status": {"observedGeneration": 1, "readyReplicas": 1, "availableReplicas": 1, "updatedReplicas": 1}
    });
    let mut copy = written_by("operator", make_copied_obj(rule, status.clone()));
    copy.metadata.generation = Some(1);
    assert!(declared_rule(&copy).is_none());
    assert!(check_readiness(&copy, gk("StatefulSet")));

    let mut unrecorded = make_copied_obj(rule, status.clone());
    unrecorded.metadata.generation = Some(1);
    assert!(declared_rule(&unrecorded).is_none());

    let mut applied = make_annotated_obj(rule, status);
    applied.metadata.generation = Some(1);
    assert_eq!(declared_rule(&applied), Some(rule));
    assert!(!check_readiness(&applied, gk("StatefulSet")));
}

/// Without a declared rule, Kix reads only `Ready` and `Available`. A status
/// with neither says nothing Kix can read, so it counts as ready, whichever
/// other conditions the controller has written by then.
#[test]
fn undeclared_custom_kind_uses_generic_conditions() {
    let with = |conditions: &[(&str, &str)]| {
        let conditions: Vec<Value> = conditions
            .iter()
            .map(|(kind, status)| json!({"type": kind, "status": status}))
            .collect();
        let obj = make_obj(json!({"status": {"conditions": conditions}}));
        check_readiness(&obj, gk("SomeCustomResource"))
    };
    assert!(with(&[]));
    assert!(with(&[("Accepted", "True")]));
    assert!(with(&[("Accepted", "False")]));
    assert!(with(&[("Accepted", "True"), ("Ready", "True")]));
    assert!(with(&[("Available", "True"), ("Ready", "False")]));
    for status in ["False", "Unknown"] {
        assert!(!with(&[("Accepted", "True"), ("Ready", status)]));
        assert!(!with(&[("Available", status)]));
    }
}

/// While Kix waits for a kind without a rule, it says what the conditions it
/// reads report.
#[test]
fn undeclared_custom_kind_reports_the_conditions_kix_reads() {
    let obj = make_obj(json!({"status": {"conditions": [
        {"type": "Accepted", "status": "True"},
        {"type": "Ready", "status": "False", "message": "no endpoint yet"},
    ]}}));
    assert_eq!(
        not_ready_reason(&obj, gk("SomeCustomResource")),
        "currently Ready=False (no endpoint yet)"
    );
}

#[test]
fn crd_established() {
    let obj = make_obj(json!({
        "status": {
            "conditions": [
                {"type": "Established", "status": "True"},
                {"type": "NamesAccepted", "status": "True"},
            ]
        }
    }));
    assert!(check_readiness(&obj, gk("CustomResourceDefinition")));
}

#[test]
fn crd_not_established() {
    let obj = make_obj(json!({
        "status": {
            "conditions": [
                {"type": "Established", "status": "False"},
            ]
        }
    }));
    assert!(!check_readiness(&obj, gk("CustomResourceDefinition")));
}

#[test]
fn job_completed() {
    let obj = make_obj(json!({
        "status": {"succeeded": 1}
    }));
    assert!(check_readiness(&obj, gk("Job")));
}

#[test]
fn expectations_are_read_from_the_annotation() {
    let manifest = json!({
        "kind": "Deployment",
        "metadata": {
            "name": "ctrl",
            "namespace": "ingress-system",
            "annotations": { keys::EXPECTS: "v1|Secret|ctrl-admission,cert-manager.io/v1|Certificate|c,broken" }
        }
    });
    let got = expectations(&manifest);
    assert_eq!(got.len(), 2);
    assert_eq!(got[0].api_version, "v1");
    assert_eq!(got[0].kind, "Secret");
    assert_eq!(got[0].name, "ctrl-admission");
    assert_eq!(got[1].api_version, "cert-manager.io/v1");
    assert_eq!(got[1].display(), "Certificate/c");
    assert!(expectations(&json!({ "metadata": { "name": "n" } })).is_empty());
}

#[test]
fn import_marker_parsed() {
    let manifest = json!({
        "apiVersion": keys::API_VERSION,
        "kind": "PackageInstance",
        "metadata": {
            "name": "crd-ref-stackgres-operator-sgclusters-stackgres-io",
            "namespace": "data",
            "annotations": {
                keys::MODE: "import",
                keys::IMPORT_KIND: "CustomResourceDefinition",
                keys::IMPORT_API_VERSION: "apiextensions.k8s.io/v1",
                keys::IMPORT_NAME: "sgclusters.stackgres.io",
            }
        }
    });
    let target = import_target_from_manifest(&manifest)
        .unwrap()
        .expect("should parse");
    assert_eq!(target.kind, "CustomResourceDefinition");
    assert_eq!(target.api_version, "apiextensions.k8s.io/v1");
    assert_eq!(target.name, "sgclusters.stackgres.io");
    // CRDs are cluster-scoped; namespace is always None regardless of
    // the marker's own metadata.namespace.
    assert_eq!(target.namespace, None);
    assert!(target.expected_keys.is_empty());
}

#[test]
fn secret_import_marker_inherits_marker_namespace() {
    // A namespaced import without kix.run/import-namespace takes its
    // namespace from the marker's own metadata.namespace.
    let manifest = json!({
        "apiVersion": keys::API_VERSION,
        "kind": "PackageInstance",
        "metadata": {
            "name": "secret-ref-myapp-db-creds",
            "namespace": "myapp",
            "annotations": {
                keys::MODE: "import",
                keys::IMPORT_KIND: "Secret",
                keys::IMPORT_API_VERSION: "v1",
                keys::IMPORT_NAME: "db-creds",
                keys::IMPORT_SECRET_KEYS: "username,password",
            }
        }
    });
    let target = import_target_from_manifest(&manifest)
        .unwrap()
        .expect("should parse");
    assert_eq!(target.kind, "Secret");
    assert_eq!(target.name, "db-creds");
    assert_eq!(target.namespace.as_deref(), Some("myapp"));
    assert_eq!(target.expected_keys, vec!["username", "password"]);
}

#[test]
fn import_marker_names_target_in_another_namespace() {
    // GKE Autopilot refuses writes to kube-system, so the platform-dns marker
    // lives in gke-managed and names the Service's namespace.
    let manifest = json!({
        "apiVersion": keys::API_VERSION,
        "kind": "PackageInstance",
        "metadata": {
            "name": "platform-dns",
            "namespace": "gke-managed",
            "annotations": {
                keys::MODE: "import",
                keys::IMPORT_KIND: "Service",
                keys::IMPORT_API_VERSION: "v1",
                keys::IMPORT_NAME: "kube-dns",
                keys::IMPORT_NAMESPACE: "kube-system",
            }
        }
    });
    let target = import_target_from_manifest(&manifest)
        .unwrap()
        .expect("should parse");
    assert_eq!(target.name, "kube-dns");
    assert_eq!(target.namespace.as_deref(), Some("kube-system"));
    assert!(!target.existence_only);
}

#[test]
fn import_marker_asks_only_for_existence() {
    let marker = |wait_for: &str| {
        json!({
            "apiVersion": keys::API_VERSION,
            "kind": "PackageInstance",
            "metadata": {
                "name": "broker",
                "namespace": "queue",
                "annotations": {
                    keys::MODE: "import",
                    keys::IMPORT_KIND: "Service",
                    keys::IMPORT_API_VERSION: "v1",
                    keys::IMPORT_NAME: "broker",
                    keys::IMPORT_WAIT_FOR: wait_for,
                }
            }
        })
    };
    let existence_only = |wait_for| {
        import_target_from_manifest(&marker(wait_for))
            .unwrap()
            .expect("should parse")
            .existence_only
    };
    assert!(existence_only("existence"));
    // A value from a later library makes the deploy wait, as without the key.
    assert!(!existence_only("something-else"));
}

#[test]
fn secret_import_marker_no_keys_annotation() {
    let manifest = json!({
        "apiVersion": keys::API_VERSION,
        "kind": "PackageInstance",
        "metadata": {
            "name": "secret-ref-myapp-bootstrap",
            "namespace": "myapp",
            "annotations": {
                keys::MODE: "import",
                keys::IMPORT_KIND: "Secret",
                keys::IMPORT_API_VERSION: "v1",
                keys::IMPORT_NAME: "bootstrap",
            }
        }
    });
    let target = import_target_from_manifest(&manifest)
        .unwrap()
        .expect("should parse");
    assert!(target.expected_keys.is_empty());
}

#[test]
fn import_marker_without_kind_has_no_target() {
    // A kind-less import (`kix.mkImport` with no `kind`) names nothing
    // the deploy can look up, so the marker is not waited on.
    let manifest = json!({
        "apiVersion": keys::API_VERSION,
        "kind": "PackageInstance",
        "metadata": {
            "name": "platform-storage",
            "namespace": "kube-system",
            "annotations": {
                keys::MODE: "import",
                keys::IMPORT_NAME: "standard",
            }
        }
    });
    assert!(import_target_from_manifest(&manifest).unwrap().is_none());
    // The marker itself is ready as soon as it exists.
    assert!(is_immediate_kind(
        crate::manifest::kinds::GroupKind::new(keys::GROUP, "PackageInstance"),
        false
    ));
}

#[test]
fn crd_ref_marker_carries_served_versions() {
    let marker = |extra: Value| {
        let mut annotations = json!({
            keys::MODE: "import",
            keys::IMPORT_KIND: "CustomResourceDefinition",
            keys::IMPORT_API_VERSION: "apiextensions.k8s.io/v1",
            keys::IMPORT_NAME: "scrapeconfigs.monitoring.coreos.com",
            keys::CRD_KIND: "ScrapeConfig",
            keys::CRD_VERSION: "v1alpha1",
        });
        for (k, v) in extra.as_object().unwrap() {
            annotations[k] = v.clone();
        }
        json!({
            "apiVersion": keys::API_VERSION,
            "kind": "PackageInstance",
            "metadata": {
                "name": "crd-ref-vm-scrapeconfigs-monitoring-coreos-com",
                "namespace": "monitoring",
                "annotations": annotations,
            }
        })
    };
    let listed = import_target_from_manifest(&marker(json!({
        keys::CRD_SERVED_VERSIONS: "v1alpha1,v1beta1"
    })))
    .unwrap()
    .unwrap();
    assert_eq!(listed.served_versions, vec!["v1alpha1", "v1beta1"]);

    // `crd-version` is the default version, not a served list, so a CRD
    // ref marker without `crd-served-versions` is refused.
    for extra in [json!({}), json!({ keys::CRD_SERVED_VERSIONS: "" })] {
        let err = import_target_from_manifest(&marker(extra)).unwrap_err();
        assert_eq!(
            err.marker,
            "PackageInstance monitoring/crd-ref-vm-scrapeconfigs-monitoring-coreos-com"
        );
        let message = err.to_string();
        assert!(message.contains(keys::CRD_SERVED_VERSIONS), "{message}");
        assert!(message.contains("ScrapeConfig"), "{message}");
    }
}

#[test]
fn crd_import_that_is_not_a_crd_ref_has_no_served_versions() {
    // `kix.mkImport { kind = "CustomResourceDefinition"; }` writes no
    // `crd-kind`, so the deploy waits for the CRD without a version check.
    let manifest = json!({
        "apiVersion": keys::API_VERSION,
        "kind": "PackageInstance",
        "metadata": {
            "name": "external-crds",
            "namespace": "monitoring",
            "annotations": {
                keys::MODE: "import",
                keys::IMPORT_KIND: "CustomResourceDefinition",
                keys::IMPORT_API_VERSION: "apiextensions.k8s.io/v1",
                keys::IMPORT_NAME: "scrapeconfigs.monitoring.coreos.com",
            }
        }
    });
    let target = import_target_from_manifest(&manifest).unwrap().unwrap();
    assert!(target.served_versions.is_empty());
    assert!(target.namespace.is_none());
}

#[test]
fn non_crd_import_has_no_served_versions() {
    let manifest = json!({
        "apiVersion": keys::API_VERSION,
        "kind": "PackageInstance",
        "metadata": {
            "name": "secret-ref-myapp-bootstrap",
            "namespace": "myapp",
            "annotations": {
                keys::MODE: "import",
                keys::IMPORT_KIND: "Secret",
                keys::IMPORT_API_VERSION: "v1",
                keys::IMPORT_NAME: "bootstrap",
                keys::CRD_VERSION: "v1",
            }
        }
    });
    let target = import_target_from_manifest(&manifest).unwrap().unwrap();
    assert!(target.served_versions.is_empty());
}

#[test]
fn crd_served_version_check() {
    let crd = json!({
        "spec": {
            "versions": [
                { "name": "v1", "served": true, "storage": true },
                { "name": "v1beta1", "served": false, "storage": false },
            ]
        }
    });
    let wanted = |vs: &[&str]| vs.iter().map(|v| v.to_string()).collect::<Vec<_>>();
    // Served.
    assert!(unserved_crd_versions(&crd, &wanted(&["v1"])).is_empty());
    // Listed but not served, and absent.
    assert_eq!(
        unserved_crd_versions(&crd, &wanted(&["v1", "v1beta1", "v2"])),
        vec!["v1beta1", "v2"]
    );
    // No declared versions (an import that is not a CRD ref): nothing to check.
    assert!(unserved_crd_versions(&crd, &[]).is_empty());
    assert_eq!(served_crd_versions(&crd), vec!["v1"]);
}

#[test]
fn import_marker_non_import_mode_ignored() {
    let manifest = json!({
        "apiVersion": keys::API_VERSION,
        "kind": "PackageInstance",
        "metadata": {
            "annotations": { keys::MODE: "normal" }
        }
    });
    assert!(import_target_from_manifest(&manifest).unwrap().is_none());
}

#[test]
fn import_marker_non_packageinstance_ignored() {
    let manifest = json!({
        "kind": "ConfigMap",
        "metadata": {
            "annotations": {
                keys::MODE: "import",
                keys::IMPORT_KIND: "Secret",
                keys::IMPORT_API_VERSION: "v1",
                keys::IMPORT_NAME: "foo",
            }
        }
    });
    assert!(import_target_from_manifest(&manifest).unwrap().is_none());
}

#[test]
fn check_secret_keys_all_present() {
    let secret = json!({
        "data": {
            "username": "YWRtaW4=",
            "password": "czNjcjN0",
        }
    });
    let missing = check_secret_keys(&secret, &["username".into(), "password".into()]);
    assert!(missing.is_empty());
}

#[test]
fn check_secret_keys_some_missing() {
    let secret = json!({
        "data": {
            "username": "YWRtaW4=",
        }
    });
    let missing = check_secret_keys(
        &secret,
        &["username".into(), "password".into(), "token".into()],
    );
    assert_eq!(missing, vec!["password", "token"]);
}

#[test]
fn check_secret_keys_no_data_field() {
    let secret = json!({});
    let missing = check_secret_keys(&secret, &["username".into()]);
    assert_eq!(missing, vec!["username"]);
}

#[test]
fn split_api_version_core() {
    assert_eq!(split_api_version("v1"), ("", "v1"));
    assert_eq!(split_api_version("apps/v1"), ("apps", "v1"));
    assert_eq!(
        split_api_version("apiextensions.k8s.io/v1"),
        ("apiextensions.k8s.io", "v1")
    );
}

#[test]
fn generic_cr_ready() {
    let obj = make_obj(json!({
        "status": {
            "conditions": [
                {"type": "Ready", "status": "True"}
            ]
        }
    }));
    assert!(check_readiness(&obj, gk("SomeCustomResource")));
}

#[test]
fn pod_image_pull_backoff_is_terminal() {
    let pod = json!({
        "metadata": {"name": "app-abc"},
        "status": {
            "containerStatuses": [{
                "name": "main",
                "state": {"waiting": {
                    "reason": "ImagePullBackOff",
                    "message": "Back-off pulling image registry/foo:v3"
                }},
                "restartCount": 0
            }]
        }
    });
    let (reason, msg) = classify_pod_terminal(&pod).expect("terminal");
    assert_eq!(reason, TerminalReason::ImagePull);
    assert!(msg.contains("app-abc/main"));
    assert!(msg.contains("ImagePullBackOff"));
}

#[test]
fn pod_err_image_pull_is_terminal() {
    let pod = json!({
        "metadata": {"name": "p"},
        "status": {
            "containerStatuses": [{
                "name": "c",
                "state": {"waiting": {"reason": "ErrImagePull", "message": "not found"}},
                "restartCount": 0
            }]
        }
    });
    assert_eq!(
        classify_pod_terminal(&pod).map(|(r, _)| r),
        Some(TerminalReason::ImagePull)
    );
}

#[test]
fn pod_create_container_config_error_is_terminal() {
    let pod = json!({
        "metadata": {"name": "p"},
        "status": {
            "containerStatuses": [{
                "name": "c",
                "state": {"waiting": {
                    "reason": "CreateContainerConfigError",
                    "message": "secret 'creds' not found"
                }},
                "restartCount": 0
            }]
        }
    });
    let (reason, msg) = classify_pod_terminal(&pod).expect("terminal");
    assert_eq!(reason, TerminalReason::ContainerConfig);
    assert!(msg.contains("creds"));
}

#[test]
fn pod_crashloop_below_threshold_not_terminal() {
    let pod = json!({
        "metadata": {"name": "p"},
        "status": {
            "containerStatuses": [{
                "name": "c",
                "state": {"waiting": {"reason": "CrashLoopBackOff"}},
                "restartCount": 1
            }]
        }
    });
    assert!(classify_pod_terminal(&pod).is_none());
}

#[test]
fn pod_crashloop_at_threshold_is_terminal() {
    let pod = json!({
        "metadata": {"name": "p"},
        "status": {
            "containerStatuses": [{
                "name": "c",
                "state": {"waiting": {"reason": "CrashLoopBackOff"}},
                "restartCount": 3,
                "lastState": {
                    "terminated": {"reason": "Error", "exitCode": 1}
                }
            }]
        }
    });
    let (reason, msg) = classify_pod_terminal(&pod).expect("terminal");
    assert_eq!(reason, TerminalReason::CrashLoop);
    assert!(msg.contains("restarts"));
    assert!(msg.contains("Error"));
}

#[test]
fn pod_terminated_error_with_restarts_is_terminal() {
    // Job pods between restart attempts show state=terminated rather than
    // waiting/CrashLoopBackOff. This must still be caught as terminal.
    let pod = json!({
        "metadata": {"name": "job-pod-abc"},
        "status": {
            "containerStatuses": [{
                "name": "create",
                "state": {"terminated": {"reason": "Error", "exitCode": 1, "finishedAt": "2026-01-01T00:00:00Z"}},
                "lastState": {"terminated": {"reason": "Error", "exitCode": 1}},
                "restartCount": 4
            }]
        }
    });
    let (reason, msg) = classify_pod_terminal(&pod).expect("terminal");
    assert_eq!(reason, TerminalReason::CrashLoop);
    assert!(msg.contains("terminated with Error"));
    assert!(msg.contains("exit=1"));
    assert!(msg.contains("4 restarts"));
}

#[test]
fn pod_terminated_error_below_threshold_not_terminal() {
    let pod = json!({
        "metadata": {"name": "job-pod-abc"},
        "status": {
            "containerStatuses": [{
                "name": "create",
                "state": {"terminated": {"reason": "Error", "exitCode": 1}},
                "restartCount": 1
            }]
        }
    });
    assert!(classify_pod_terminal(&pod).is_none());
}

#[test]
fn pod_terminated_success_not_terminal() {
    // Exit code 0 is a successful termination (normal for Jobs), not a failure.
    let pod = json!({
        "metadata": {"name": "job-pod-abc"},
        "status": {
            "containerStatuses": [{
                "name": "create",
                "state": {"terminated": {"reason": "Completed", "exitCode": 0}},
                "restartCount": 0
            }]
        }
    });
    assert!(classify_pod_terminal(&pod).is_none());
}

#[test]
fn pod_init_container_failures_detected() {
    let pod = json!({
        "metadata": {"name": "p"},
        "status": {
            "initContainerStatuses": [{
                "name": "init",
                "state": {"waiting": {
                    "reason": "ImagePullBackOff",
                    "message": "x"
                }},
                "restartCount": 0
            }],
            "containerStatuses": []
        }
    });
    assert_eq!(
        classify_pod_terminal(&pod).map(|(r, _)| r),
        Some(TerminalReason::ImagePull)
    );
}

#[test]
fn pod_healthy_not_terminal() {
    let pod = json!({
        "metadata": {"name": "p"},
        "status": {
            "containerStatuses": [{
                "name": "c",
                "state": {"running": {"startedAt": "2024-01-01T00:00:00Z"}},
                "restartCount": 0
            }]
        }
    });
    assert!(classify_pod_terminal(&pod).is_none());
}

#[test]
fn deployment_progress_deadline_is_terminal() {
    let obj = json!({
        "status": {
            "conditions": [
                {"type": "Available", "status": "False"},
                {
                    "type": "Progressing",
                    "status": "False",
                    "reason": "ProgressDeadlineExceeded",
                    "message": "ReplicaSet \"app-xyz\" has timed out progressing."
                }
            ]
        }
    });
    let (reason, msg) = classify_workload_terminal(&obj, gk("Deployment")).expect("terminal");
    assert_eq!(reason, TerminalReason::ProgressDeadline);
    assert!(msg.contains("timed out"));
}

#[test]
fn deployment_progressing_true_not_terminal() {
    let obj = json!({
        "status": {
            "conditions": [
                {"type": "Progressing", "status": "True", "reason": "NewReplicaSetAvailable"}
            ]
        }
    });
    assert!(classify_workload_terminal(&obj, gk("Deployment")).is_none());
}

#[test]
fn job_backoff_exceeded_is_terminal() {
    let obj = json!({
        "spec": {"backoffLimit": 2},
        "status": {"failed": 3}
    });
    let (reason, _) = classify_workload_terminal(&obj, gk("Job")).expect("terminal");
    assert_eq!(reason, TerminalReason::JobBackoffExceeded);
}

#[test]
fn job_within_backoff_not_terminal() {
    let obj = json!({
        "spec": {"backoffLimit": 6},
        "status": {"failed": 2}
    });
    assert!(classify_workload_terminal(&obj, gk("Job")).is_none());
}

#[test]
fn job_failed_condition_is_terminal() {
    let obj = json!({
        "spec": {"backoffLimit": 6},
        "status": {
            "failed": 1,
            "conditions": [
                {"type": "Failed", "status": "True", "reason": "DeadlineExceeded", "message": "Job was active longer than specified deadline"}
            ]
        }
    });
    let (reason, msg) = classify_workload_terminal(&obj, gk("Job")).expect("terminal");
    assert_eq!(reason, TerminalReason::JobBackoffExceeded);
    assert!(msg.contains("DeadlineExceeded"));
}

#[test]
fn job_with_succeeded_and_failed_condition_is_terminal() {
    // A Job can have succeeded >= 1 (some pods completed) while also
    // having a Failed condition. The terminal check must win over the
    // readiness check so we don't report Ready for a broken Job.
    let obj = json!({
        "spec": {"backoffLimit": 2},
        "status": {
            "succeeded": 1,
            "failed": 3,
            "conditions": [
                {"type": "Failed", "status": "True", "reason": "BackoffLimitExceeded", "message": "Job has reached the specified backoff limit"}
            ]
        }
    });
    // The job IS "ready" by the succeeded check...
    assert!(check_job_ready(&obj));
    // ...but it IS terminal due to the failed condition.
    let (reason, _) = classify_workload_terminal(&obj, gk("Job")).expect("terminal");
    assert_eq!(reason, TerminalReason::JobBackoffExceeded);
}

#[test]
fn workload_label_selector_builds_sorted() {
    let obj = json!({
        "spec": {
            "selector": {
                "matchLabels": {
                    "app": "foo",
                    "release": "v1"
                }
            }
        }
    });
    assert_eq!(
        workload_label_selector(&obj).as_deref(),
        Some("app=foo,release=v1")
    );
}

#[test]
fn workload_label_selector_missing_returns_none() {
    let obj = json!({"spec": {}});
    assert!(workload_label_selector(&obj).is_none());
}

/// Build a live rollout workload with a uid, a generation, and the
/// generation its controller last observed.
fn rollout_workload(generation: i64, observed: Option<i64>, image: &str) -> DynamicObject {
    let mut status = json!({});
    if let Some(observed) = observed {
        status["observedGeneration"] = json!(observed);
    }
    DynamicObject {
        metadata: ObjectMeta {
            name: Some("web".into()),
            uid: Some("deploy-uid".into()),
            generation: Some(generation),
            ..Default::default()
        },
        types: None,
        data: json!({
            "spec": {
                "selector": {"matchLabels": {"app": "web"}},
                "template": {
                    "metadata": {"labels": {"app": "web"}},
                    "spec": {"containers": [{"name": "web", "image": image}]}
                }
            },
            "status": status
        }),
    }
}

fn replicaset(owner: &str, hash: &str, revision: i64, image: &str) -> Value {
    json!({
        "metadata": {
            "name": format!("web-{hash}"),
            "annotations": {"deployment.kubernetes.io/revision": revision.to_string()},
            "ownerReferences": [{"kind": "Deployment", "name": "web", "uid": owner}]
        },
        "spec": {
            "selector": {"matchLabels": {"app": "web", "pod-template-hash": hash}},
            "template": {
                "metadata": {"labels": {"app": "web", "pod-template-hash": hash}},
                "spec": {"containers": [{"name": "web", "image": image}]}
            }
        }
    })
}

#[test]
fn rollout_is_not_judged_before_the_controller_observes_it() {
    let behind = rollout_workload(3, Some(2), "web:1");
    let caught_up = rollout_workload(3, Some(3), "web:1");
    let never_seen = rollout_workload(1, None, "web:1");
    for kind in ["Deployment", "StatefulSet", "DaemonSet"] {
        assert!(!rollout_observed(&behind, gk(kind)), "{kind}");
        assert!(rollout_observed(&caught_up, gk(kind)), "{kind}");
        assert!(!rollout_observed(&never_seen, gk(kind)), "{kind}");
    }
    assert!(rollout_observed(&behind, gk("Job")));
}

#[test]
fn restored_template_selects_its_reused_replicaset() {
    // `kubectl set image` to a missing image made revision 2. A deploy then
    // restored web:1, and the controller has caught up with the generation
    // but has not yet raised the reused ReplicaSet's revision.
    let deployment = rollout_workload(3, Some(3), "web:1");
    let replicasets = vec![
        replicaset("deploy-uid", "good", 1, "web:1"),
        replicaset("deploy-uid", "bad", 2, "web:missing"),
    ];
    let current = current_replicaset(&deployment, &replicasets).expect("current ReplicaSet");
    assert_eq!(current["metadata"]["name"], "web-good");
}

#[test]
fn replicaset_of_another_owner_is_never_current() {
    let deployment = rollout_workload(1, Some(1), "web:1");
    let replicasets = vec![replicaset("other-uid", "good", 1, "web:1")];
    assert!(current_replicaset(&deployment, &replicasets).is_none());
}

#[test]
fn no_replicaset_is_current_before_the_controller_creates_one() {
    let deployment = rollout_workload(2, Some(2), "web:2");
    let replicasets = vec![replicaset("deploy-uid", "old", 1, "web:1")];
    assert!(current_replicaset(&deployment, &replicasets).is_none());
}

#[test]
fn daemonset_current_revision_is_the_highest_owned_one() {
    let daemonset = rollout_workload(4, Some(4), "agent:1");
    let revision = |owner: &str, hash: &str, revision: i64| {
        json!({
            "metadata": {
                "labels": {"controller-revision-hash": hash},
                "ownerReferences": [{"kind": "DaemonSet", "uid": owner}]
            },
            "revision": revision
        })
    };
    let revisions = vec![
        revision("deploy-uid", "old", 2),
        revision("deploy-uid", "new", 3),
        revision("other-uid", "foreign", 9),
    ];
    assert_eq!(
        current_daemonset_revision_hash(&daemonset, &revisions).as_deref(),
        Some("new")
    );
}

fn pod_with_message(container: &str, message: &str) -> Value {
    json!({
        "status": {
            "containerStatuses": [{
                "name": container,
                "state": { "terminated": { "exitCode": 1, "message": message } }
            }]
        }
    })
}

#[test]
fn termination_output_carries_the_probe_lines() {
    let pods = vec![pod_with_message(
        "probe",
        "FAIL  1 of 2 agent replicas scraped and up\nFAIL  targets down: x\n2 check(s) still failing after 90s\n\n",
    )];
    assert_eq!(
        termination_output(&pods),
        vec![
            "FAIL  1 of 2 agent replicas scraped and up",
            "FAIL  targets down: x",
            "2 check(s) still failing after 90s",
        ]
    );
}

#[test]
fn termination_output_reads_last_state_and_prefixes_when_several() {
    let pods = vec![json!({
        "status": {
            "containerStatuses": [
                { "name": "a", "state": { "waiting": {} },
                  "lastState": { "terminated": { "message": "from a" } } },
                { "name": "b", "state": { "terminated": { "message": "from b" } } },
                { "name": "quiet", "state": { "terminated": { "message": "" } } }
            ]
        }
    })];
    assert_eq!(termination_output(&pods), vec!["a: from a", "b: from b"]);
}

#[test]
fn termination_output_reads_the_newest_pod_only() {
    let mut first = pod_with_message("probe", "attempt 1");
    first["status"]["startTime"] = json!("2026-09-08T10:00:00Z");
    let mut second = pod_with_message("probe", "attempt 2");
    second["status"]["startTime"] = json!("2026-09-08T10:05:00Z");
    assert_eq!(
        termination_output(&[second.clone(), first.clone()]),
        vec!["attempt 2"]
    );
    assert_eq!(termination_output(&[first, second]), vec!["attempt 2"]);
}

#[test]
fn termination_output_keeps_the_tail() {
    let message: String = (1..=25).map(|i| format!("line {i}\n")).collect();
    let out = termination_output(&[pod_with_message("probe", &message)]);
    assert_eq!(out.len(), TERMINATION_OUTPUT_LINES + 1);
    assert_eq!(out[0], "... 5 earlier lines, see kubectl logs");
    assert_eq!(out[1], "line 6");
    assert_eq!(out[TERMINATION_OUTPUT_LINES], "line 25");
}

#[test]
fn termination_output_is_empty_without_a_message() {
    let pods = vec![
        json!({ "status": { "containerStatuses": [{ "name": "probe", "state": { "terminated": { "exitCode": 1 } } }] } }),
    ];
    assert!(termination_output(&pods).is_empty());
    assert!(termination_output(&[]).is_empty());
}

#[test]
fn fingerprint_changes_when_replicas_progress() {
    let before = make_obj(json!({
        "metadata": {"name": "app", "generation": 1},
        "spec": {"replicas": 3},
        "status": {"observedGeneration": 1, "readyReplicas": 0, "availableReplicas": 0, "updatedReplicas": 1}
    }));
    let after = make_obj(json!({
        "metadata": {"name": "app", "generation": 1},
        "spec": {"replicas": 3},
        "status": {"observedGeneration": 1, "readyReplicas": 1, "availableReplicas": 1, "updatedReplicas": 2}
    }));
    let fp1 = progress_fingerprint(&before, gk("Deployment"), &[]);
    let fp2 = progress_fingerprint(&after, gk("Deployment"), &[]);
    assert_ne!(
        fp1, fp2,
        "ready/updated count changes must register as progress"
    );
}

#[test]
fn fingerprint_stable_when_nothing_moves() {
    let obj = make_obj(json!({
        "metadata": {"name": "app", "generation": 1},
        "spec": {"replicas": 3},
        "status": {"observedGeneration": 1, "readyReplicas": 0, "availableReplicas": 0, "updatedReplicas": 0}
    }));
    let fp1 = progress_fingerprint(&obj, gk("Deployment"), &[]);
    let fp2 = progress_fingerprint(&obj, gk("Deployment"), &[]);
    assert_eq!(fp1, fp2);
}

#[test]
fn fingerprint_changes_on_pod_phase_transition() {
    let obj = make_obj(json!({
        "metadata": {"name": "app", "generation": 1},
        "spec": {"replicas": 1},
        "status": {"observedGeneration": 1, "readyReplicas": 0, "availableReplicas": 0, "updatedReplicas": 1}
    }));
    let pods_pending = vec![json!({
        "status": {
            "phase": "Pending",
            "containerStatuses": [{
                "state": {"waiting": {"reason": "ContainerCreating"}},
                "restartCount": 0
            }]
        }
    })];
    let pods_running = vec![json!({
        "status": {
            "phase": "Running",
            "containerStatuses": [{
                "state": {"running": {}},
                "restartCount": 0
            }]
        }
    })];
    let fp1 = progress_fingerprint(&obj, gk("Deployment"), &pods_pending);
    let fp2 = progress_fingerprint(&obj, gk("Deployment"), &pods_running);
    assert_ne!(
        fp1, fp2,
        "Pending→Running pod transition must register as progress"
    );
}

#[test]
fn fingerprint_changes_on_restart_count_bump() {
    let obj = make_obj(json!({
        "spec": {"replicas": 1},
        "status": {"observedGeneration": 1}
    }));
    let pods_low = vec![json!({
        "status": {
            "phase": "Running",
            "containerStatuses": [{"state": {"running": {}}, "restartCount": 1}]
        }
    })];
    let pods_high = vec![json!({
        "status": {
            "phase": "Running",
            "containerStatuses": [{"state": {"running": {}}, "restartCount": 2}]
        }
    })];
    let fp1 = progress_fingerprint(&obj, gk("Deployment"), &pods_low);
    let fp2 = progress_fingerprint(&obj, gk("Deployment"), &pods_high);
    assert_ne!(fp1, fp2, "restart count bump should register as progress");
}

// ---- Declared failure states ----

const CILIUM_RULE: &str = r#"{"condition":{"status":"True","type":"Valid"},"failed":[{"condition":{"status":"False","type":"Valid"}}]}"#;

fn valid_false(extra: Value) -> Value {
    let mut c = json!({
        "type": "Valid",
        "status": "False",
        "message": "rule must have at least one of Ingress, IngressDeny, Egress, EgressDeny"
    });
    if let (Some(c), Some(extra)) = (c.as_object_mut(), extra.as_object()) {
        c.extend(extra.clone());
    }
    json!({"status": {"conditions": [c]}})
}

const CILIUM_MESSAGE: &str = "its controller rejected it with Valid=False: rule must have at least one of Ingress, IngressDeny, Egress, EgressDeny. This will not fix itself, so Kix stopped waiting. Change this CiliumNetworkPolicy in the package or cluster definition that creates it, then deploy again.";

#[test]
fn declared_failed_rules_parse_beside_the_ready_rule() {
    let parsed = declared_readiness(&make_annotated_obj(CILIUM_RULE, json!({}))).expect("parses");
    assert!(matches!(parsed.ready, ReadyRule::Condition { .. }));
    assert_eq!(
        parsed.failed,
        vec![FailedRule::Condition {
            condition_type: "Valid".into(),
            status: "False".into(),
            reason: None,
        }]
    );

    let mixed = r#"{"equals":"Completed","failed":[{"equals":"Failed","path":"/status/phase"},{"condition":{"reason":"Invalid","status":"False","type":"Accepted"}}],"path":"/status/phase"}"#;
    let parsed = declared_readiness(&make_annotated_obj(mixed, json!({}))).expect("parses");
    assert!(matches!(parsed.ready, ReadyRule::Path { .. }));
    assert_eq!(
        parsed.failed,
        vec![
            FailedRule::Path {
                path: "/status/phase".into(),
                equals: "Failed".into(),
                rejected: false,
                hint: None,
                message: Vec::new(),
            },
            FailedRule::Condition {
                condition_type: "Accepted".into(),
                status: "False".into(),
                reason: Some("Invalid".into()),
            },
        ]
    );
}

// An annotation written before `failed` existed parses as before and
// declares no failure state, so the deploy waits as it did.
#[test]
fn declared_readiness_without_failed_key_parses_as_before() {
    let parsed =
        declared_readiness(&make_annotated_obj(CONDITION_RULE, json!({}))).expect("parses");
    assert!(parsed.failed.is_empty());
    let rejected = make_annotated_obj(
        CONDITION_RULE,
        json!({"status": {"conditions": [{"type": "Bootstrapped", "status": "False"}]}}),
    );
    assert!(declared_failure(&rejected, gk("SGCluster"), None).is_none());
    assert!(!check_readiness(&rejected, gk("SGCluster")));

    let parsed = declared_readiness(&make_annotated_obj(VM_RULE, json!({}))).expect("parses");
    assert!(parsed.failed.is_empty());
}

// A `failed` entry this CLI cannot read is dropped on its own; the ready
// rule and the other entries still apply.
#[test]
fn declared_failed_rules_drop_malformed_entries() {
    let rule = r#"{"condition":{"status":"True","type":"Valid"},"failed":[{"condition":{"type":"Valid"}},"nope",{"path":"/status/x"},{"condition":{"status":"False","type":"Valid"}}]}"#;
    let parsed = declared_readiness(&make_annotated_obj(rule, json!({}))).expect("parses");
    assert_eq!(parsed.failed.len(), 1);

    let not_a_list = r#"{"condition":{"status":"True","type":"Valid"},"failed":{"condition":{"status":"False","type":"Valid"}}}"#;
    let parsed = declared_readiness(&make_annotated_obj(not_a_list, json!({}))).expect("parses");
    assert!(parsed.failed.is_empty());
    let ready = make_annotated_obj(
        not_a_list,
        json!({"status": {"conditions": [{"type": "Valid", "status": "True"}]}}),
    );
    assert!(check_readiness(&ready, gk("CiliumNetworkPolicy")));
}

// A matching condition whose observedGeneration has reached the object's
// generation is final at once, with the controller's reason and message.
#[test]
fn declared_failure_with_current_generation_fails_at_once() {
    let obj = with_generation(
        make_annotated_obj(CILIUM_RULE, valid_false(json!({"observedGeneration": 2}))),
        2,
    );
    let failure = declared_failure(&obj, gk("CiliumNetworkPolicy"), None).expect("matches");
    assert!(failure.confirmed);
    assert_eq!(failure.message, CILIUM_MESSAGE);
    assert!(!check_readiness(&obj, gk("CiliumNetworkPolicy")));

    let mut watch = FailureWatch::default();
    assert_eq!(
        watch.observe(Some(failure), Instant::now()),
        Some(CILIUM_MESSAGE.to_string())
    );

    // status.observedGeneration stands in for a condition without its own.
    let via_status = with_generation(
        make_annotated_obj(
            CILIUM_RULE,
            json!({"status": {"observedGeneration": 2, "conditions": [{"type": "Valid", "status": "False"}]}}),
        ),
        2,
    );
    let failure = declared_failure(&via_status, gk("CiliumNetworkPolicy"), None).expect("matches");
    assert!(failure.confirmed);
    assert_eq!(
        failure.message,
        "its controller rejected it with Valid=False. This will not fix itself, so Kix stopped waiting. Change this CiliumNetworkPolicy in the package or cluster definition that creates it, then deploy again."
    );

    // The ready state and an absent condition match no failure.
    let accepted = make_annotated_obj(
        CILIUM_RULE,
        json!({"status": {"conditions": [{"type": "Valid", "status": "True"}]}}),
    );
    assert!(declared_failure(&accepted, gk("CiliumNetworkPolicy"), None).is_none());
    assert!(
        declared_failure(
            &make_annotated_obj(CILIUM_RULE, json!({})),
            gk("CiliumNetworkPolicy"),
            None
        )
        .is_none()
    );
}

// A failure the controller reported for an older generation is its verdict
// on the previous spec, so the wait continues.
#[test]
fn declared_failure_with_stale_generation_keeps_polling() {
    let stale = with_generation(
        make_annotated_obj(CILIUM_RULE, valid_false(json!({"observedGeneration": 1}))),
        2,
    );
    assert!(declared_failure(&stale, gk("CiliumNetworkPolicy"), None).is_none());

    let stale_status = with_generation(
        make_annotated_obj(
            CILIUM_RULE,
            json!({"status": {"observedGeneration": 1, "conditions": [{"type": "Valid", "status": "False"}]}}),
        ),
        2,
    );
    assert!(declared_failure(&stale_status, gk("CiliumNetworkPolicy"), None).is_none());

    let mut watch = FailureWatch::default();
    assert_eq!(watch.observe(None, Instant::now()), None);
}

// Without any observedGeneration the match is reported unconfirmed, and the
// watch ends the wait only after the same failure has held for the grace
// period; a poll that no longer reports it starts the grace over.
#[test]
fn declared_failure_without_generation_fails_after_the_grace() {
    let obj = make_annotated_obj(CILIUM_RULE, valid_false(json!({})));
    let failure = declared_failure(&obj, gk("CiliumNetworkPolicy"), None).expect("matches");
    assert!(!failure.confirmed);
    assert_eq!(failure.message, CILIUM_MESSAGE);

    let t0 = Instant::now();
    let step = Duration::from_secs(1);
    let mut watch = FailureWatch::default();
    assert_eq!(watch.observe(Some(failure.clone()), t0), None);
    assert_eq!(
        watch.observe(Some(failure.clone()), t0 + DECLARED_FAILURE_GRACE - step),
        None
    );
    assert_eq!(
        watch.observe(Some(failure.clone()), t0 + DECLARED_FAILURE_GRACE),
        Some(CILIUM_MESSAGE.to_string())
    );

    let mut watch = FailureWatch::default();
    assert_eq!(watch.observe(Some(failure.clone()), t0), None);
    assert_eq!(watch.observe(None, t0 + step), None);
    assert_eq!(
        watch.observe(Some(failure.clone()), t0 + DECLARED_FAILURE_GRACE),
        None
    );
    assert_eq!(
        watch.observe(Some(failure), t0 + 2 * DECLARED_FAILURE_GRACE),
        Some(CILIUM_MESSAGE.to_string())
    );
}

// A declared reason narrows the match; without one any reason matches.
#[test]
fn declared_failure_reason_must_match_when_declared() {
    let rule = r#"{"condition":{"status":"True","type":"Accepted"},"failed":[{"condition":{"reason":"Invalid","status":"False","type":"Accepted"}}]}"#;
    let route = |reason: &str| {
        with_generation(
            make_annotated_obj(
                rule,
                json!({"status": {"conditions": [
                    {"type": "Accepted", "status": "False", "reason": reason, "message": "waiting", "observedGeneration": 1}
                ]}}),
            ),
            1,
        )
    };
    assert!(declared_failure(&route("Pending"), gk("HTTPRoute"), None).is_none());
    let failure = declared_failure(&route("Invalid"), gk("HTTPRoute"), None).expect("matches");
    assert_eq!(
        failure.message,
        "its controller rejected it with Accepted=False (Invalid): waiting. This will not fix itself, so Kix stopped waiting. Change this HTTPRoute in the package or cluster definition that creates it, then deploy again."
    );
}

// Strimzi writes several Warning conditions on one Kafka, each with a reason
// of its own. A declared reason is found wherever its condition stands.
#[test]
fn declared_reason_is_found_behind_another_condition_of_its_type() {
    let warning = r#"{"condition":{"reason":"KafkaStorage","status":"True","type":"Warning"}"#;
    let ready = r#""condition":{"status":"True","type":"Ready"}"#;
    let kafka = |rule: &str, reasons: &[&str]| {
        let mut conditions: Vec<Value> = reasons
            .iter()
            .map(|r| json!({"type": "Warning", "status": "True", "reason": r, "message": r}))
            .collect();
        conditions.push(json!({"type": "Ready", "status": "True"}));
        with_generation(
            make_annotated_obj(
                rule,
                json!({"status": {"observedGeneration": 1, "conditions": conditions}}),
            ),
            1,
        )
    };

    let failed = format!(r#"{{{ready},"failed":[{warning}}}]}}"#);
    let behind = kafka(&failed, &["KafkaMetadataVersion", "KafkaStorage"]);
    let failure = declared_failure(&behind, gk("Kafka"), None).expect("matches");
    assert!(
        failure
            .message
            .contains("Warning=True (KafkaStorage): KafkaStorage"),
        "{}",
        failure.message
    );
    let other = kafka(&failed, &["KafkaMetadataVersion"]);
    assert!(declared_failure(&other, gk("Kafka"), None).is_none());

    let pending = format!(r#"{{{ready},"pendingRestart":{warning}}}}}"#);
    let behind = kafka(&pending, &["KafkaMetadataVersion", "KafkaStorage"]);
    let report = declared_pending_restart(&behind, None).expect("matches");
    assert!(report.contains("Warning=True (KafkaStorage)"), "{report}");
    let other = kafka(&pending, &["KafkaMetadataVersion"]);
    assert!(declared_pending_restart(&other, None).is_none());
}

// The path form compares the scalar at the path by its text. A plain entry
// is a runtime outcome: the message names the field, quotes the declared
// `message` pointers, and ends with the package's hint or a generic step. An
// entry with `rejected` uses the spec-rejection wording.
#[test]
fn declared_failure_path_form() {
    let rule = r#"{"equals":"Completed","failed":[
        {"equals":"FailedValidation","message":["/status/validationErrors"],"path":"/status/phase","rejected":true},
        {"equals":"Failed","hint":"Velero does not run a failed backup again. Create it again under a new name.","message":["/status/failureReason"],"path":"/status/phase"},
        {"equals":"PartiallyFailed","path":"/status/phase"}
    ],"path":"/status/phase"}"#;
    let backup = |status: Value| make_annotated_obj(rule, json!({"status": status}));
    assert!(
        declared_failure(&backup(json!({"phase": "InProgress"})), gk("Backup"), None).is_none()
    );
    assert!(declared_failure(&backup(json!({"phase": "Completed"})), gk("Backup"), None).is_none());

    let parsed = declared_readiness(&backup(json!({}))).expect("parses");
    assert_eq!(
        parsed.failed[0],
        FailedRule::Path {
            path: "/status/phase".into(),
            equals: "FailedValidation".into(),
            rejected: true,
            hint: None,
            message: vec!["/status/validationErrors".into()],
        }
    );

    let no_hint = declared_failure(
        &backup(json!({"phase": "PartiallyFailed"})),
        gk("Backup"),
        None,
    )
    .expect("matches");
    assert!(!no_hint.confirmed);
    assert_eq!(
        no_hint.message,
        "its controller set status.phase=PartiallyFailed, a state it does not leave on its own, so Kix stopped waiting. Find the cause in the object's status, fix it, then deploy again."
    );

    let with_hint = with_generation(
        backup(
            json!({"phase": "Failed", "failureReason": "bucket not found.", "observedGeneration": 3}),
        ),
        3,
    );
    let failure = declared_failure(&with_hint, gk("Backup"), None).expect("matches");
    assert!(failure.confirmed);
    assert_eq!(
        failure.message,
        "its controller set status.phase=Failed (bucket not found), a state it does not leave on its own, so Kix stopped waiting. Velero does not run a failed backup again. Create it again under a new name."
    );

    // A list value is joined; an absent pointer quotes nothing.
    let rejected = declared_failure(
        &backup(
            json!({"phase": "FailedValidation", "validationErrors": ["no location", "bad ttl"]}),
        ),
        gk("Backup"),
        None,
    )
    .expect("matches");
    assert_eq!(
        rejected.message,
        "its controller rejected it with status.phase=FailedValidation: no location; bad ttl. This will not fix itself, so Kix stopped waiting. Change this Backup in the package or cluster definition that creates it, then deploy again."
    );
    let rejected = declared_failure(
        &backup(json!({"phase": "FailedValidation"})),
        gk("Backup"),
        None,
    )
    .expect("matches");
    assert!(rejected.message.starts_with(
        "its controller rejected it with status.phase=FailedValidation. This will not fix itself"
    ));

    let stale = with_generation(
        backup(json!({"phase": "Failed", "observedGeneration": 2})),
        3,
    );
    assert!(declared_failure(&stale, gk("Backup"), None).is_none());

    // A `message` that is not a pointer or a list of them drops the entry.
    let bad = r#"{"equals":"Completed","failed":[{"equals":"Failed","message":3,"path":"/status/phase"}],"path":"/status/phase"}"#;
    assert!(
        declared_readiness(&make_annotated_obj(bad, json!({})))
            .expect("parses")
            .failed
            .is_empty()
    );

    // A boolean compares by its JSON text, as the ready rule does.
    let flag = r#"{"equals":"true","failed":[{"equals":"true","path":"/status/rejected"}],"path":"/status/applied"}"#;
    let rejected = make_annotated_obj(flag, json!({"status": {"rejected": true}}));
    assert!(declared_failure(&rejected, gk("Database"), None).is_some());
    let failure = DeclaredFailure {
        message: "x".into(),
        confirmed: true,
    };
    assert_eq!(
        FailureWatch::default().observe(Some(failure), Instant::now()),
        Some("x".into())
    );
}

// A condition that carries no observedGeneration but a lastTransitionTime
// is final when it changed after this deploy applied the object, or when
// the deploy left the object unchanged; one that changed before the apply
// is the verdict on the previous spec and is not reported.
#[test]
fn declared_failure_trusts_a_transition_after_the_apply() {
    use chrono::TimeZone;
    let at =
        |t: &str| make_annotated_obj(CILIUM_RULE, valid_false(json!({"lastTransitionTime": t})));
    let applied =
        Utc.with_ymd_and_hms(2026, 11, 6, 12, 0, 0).unwrap() + chrono::Duration::milliseconds(700);
    let kind = gk("CiliumNetworkPolicy");

    assert!(declared_failure(&at("2026-11-06T11:58:00Z"), kind, Some(applied)).is_none());

    // The field has second precision, so the apply's own second counts.
    let same_second =
        declared_failure(&at("2026-11-06T12:00:00Z"), kind, Some(applied)).expect("matches");
    assert!(same_second.confirmed);
    let later =
        declared_failure(&at("2026-11-06T12:00:03Z"), kind, Some(applied)).expect("matches");
    assert!(later.confirmed);
    assert_eq!(later.message, CILIUM_MESSAGE);

    let unchanged = declared_failure(&at("2026-11-06T11:58:00Z"), kind, None).expect("matches");
    assert!(unchanged.confirmed);

    // A time Kix cannot read is treated as absent: the grace applies.
    let unreadable = declared_failure(&at("yesterday"), kind, Some(applied)).expect("matches");
    assert!(!unreadable.confirmed);

    // A current observedGeneration settles it regardless of the time.
    let by_generation = with_generation(
        make_annotated_obj(
            CILIUM_RULE,
            valid_false(
                json!({"lastTransitionTime": "2026-11-06T11:58:00Z", "observedGeneration": 2}),
            ),
        ),
        2,
    );
    assert!(
        declared_failure(&by_generation, kind, Some(applied))
            .expect("matches")
            .confirmed
    );
}

fn pulling_pod(reason: &str, message: &str) -> Value {
    json!({
        "metadata": {"name": "cnpg-operator-7d9f"},
        "status": {
            "phase": "Pending",
            "containerStatuses": [{
                "name": "manager",
                "state": {"waiting": {"reason": reason, "message": message}},
                "restartCount": 0
            }]
        }
    })
}

const TLS_TIMEOUT_PULL: &str = "failed to pull and unpack image \"ghcr.io/cloudnative-pg/cloudnative-pg:1.25.0\": failed to copy: httpReadSeeker: failed open: failed to authorize: failed to fetch anonymous token: Get \"https://ghcr.io/token?scope=repository%3Acloudnative-pg%2Fcloudnative-pg%3Apull&service=ghcr.io\": net/http: TLS handshake timeout";

#[test]
fn a_network_pull_error_keeps_the_deploy_waiting() {
    for (reason, message) in [
        ("ErrImagePull", TLS_TIMEOUT_PULL.to_string()),
        (
            "ImagePullBackOff",
            format!("Back-off pulling image \"ghcr.io/x\": ErrImagePull: {TLS_TIMEOUT_PULL}"),
        ),
    ] {
        let pod = pulling_pod(reason, &message);
        assert_eq!(classify_pod_terminal(&pod), None, "{reason}");
        let retrying = transient_pull_error(&pod).expect("transient");
        assert!(
            retrying.starts_with(&format!("pod cnpg-operator-7d9f/manager: {reason}: ")),
            "{retrying}"
        );
        assert!(retrying.contains("TLS handshake timeout"));
    }
}

#[test]
fn pull_errors_are_sorted_by_whether_a_retry_can_fix_them() {
    for transient in [
        "dial tcp 1.2.3.4:443: i/o timeout",
        "read tcp 10.0.0.1:5000->1.2.3.4:443: read: connection reset by peer",
        "dial tcp 1.2.3.4:443: connect: connection refused",
        "Get \"https://registry-1.docker.io/v2/\": EOF",
        "unexpected EOF",
        "dial tcp: lookup ghcr.io: Temporary failure in name resolution",
        "unexpected status from HEAD request: 503 Service Unavailable",
        "unexpected status code 502 Bad Gateway",
        "toomanyrequests: You have reached your pull rate limit",
        "429 Too Many Requests",
        "context deadline exceeded",
    ] {
        assert_eq!(
            classify_pull_error(transient),
            PullError::Transient,
            "{transient}"
        );
    }
    for permanent in [
        "failed to resolve reference \"ghcr.io/x:v9\": ghcr.io/x:v9: not found",
        "manifest unknown: manifest unknown",
        "pull access denied, repository does not exist or may require authorization",
        "unexpected status: 401 Unauthorized",
        "unexpected status: 403 Forbidden",
        "couldn't parse image reference \"x::y\": invalid reference format",
        "no matching manifest for linux/arm64 in the manifest list entries",
        "Back-off pulling image \"registry/foo:v3\"",
        "something Kix has not seen before",
        // A URL parameter named timeout is not a timeout.
        "Get \"https://r.example/v2/?timeout=10s\": manifest unknown",
    ] {
        assert_eq!(
            classify_pull_error(permanent),
            PullError::Permanent,
            "{permanent}"
        );
    }
}

#[test]
fn a_permanent_pull_error_still_fails_fast() {
    let pod = pulling_pod(
        "ErrImagePull",
        "failed to resolve reference \"ghcr.io/x:v9\": ghcr.io/x:v9: not found",
    );
    let (reason, msg) = classify_pod_terminal(&pod).expect("terminal");
    assert_eq!(reason, TerminalReason::ImagePull);
    assert!(msg.starts_with("pod cnpg-operator-7d9f/manager: ErrImagePull: "));
    assert_eq!(transient_pull_error(&pod), None);
}

#[test]
fn a_retried_pull_moving_between_its_two_states_is_not_progress() {
    let obj = make_obj(json!({
        "metadata": {"name": "app", "generation": 1},
        "spec": {"replicas": 1},
        "status": {"observedGeneration": 1, "readyReplicas": 0, "availableReplicas": 0, "updatedReplicas": 1}
    }));
    let err = progress_fingerprint(
        &obj,
        gk("Deployment"),
        &[pulling_pod("ErrImagePull", TLS_TIMEOUT_PULL)],
    );
    let backoff = progress_fingerprint(
        &obj,
        gk("Deployment"),
        &[pulling_pod("ImagePullBackOff", "Back-off pulling image")],
    );
    assert_eq!(err, backoff);

    let bare = |reason, message| {
        let pod = pulling_pod(reason, message);
        progress_fingerprint(&make_obj(pod.clone()), gk("Pod"), &[pod])
    };
    assert_eq!(
        bare("ErrImagePull", TLS_TIMEOUT_PULL),
        bare("ImagePullBackOff", "Back-off pulling image")
    );
}

#[test]
fn a_listed_pod_keeps_its_name_for_failure_messages() {
    let mut pod = make_obj(json!({"status": {"phase": "Pending"}}));
    pod.metadata.name = Some("web-5c7d".into());
    let value = serde_json::to_value(pod).unwrap();
    assert_eq!(value.pointer("/metadata/name"), Some(&json!("web-5c7d")));
    assert_eq!(value.pointer("/status/phase"), Some(&json!("Pending")));
}

/// Return the group and kind a test names by kind alone: a built-in kind in
/// its Kubernetes group, and any other kind in a custom resource's group.
fn gk(kind: &'static str) -> crate::manifest::kinds::GroupKind<'static> {
    use crate::manifest::kinds::{self, GroupKind};
    [
        kinds::CONFIG_MAP,
        kinds::SECRET,
        kinds::SERVICE,
        kinds::SERVICE_ACCOUNT,
        kinds::NAMESPACE,
        kinds::POD,
        kinds::PERSISTENT_VOLUME_CLAIM,
        kinds::DEPLOYMENT,
        kinds::STATEFUL_SET,
        kinds::DAEMON_SET,
        kinds::REPLICA_SET,
        kinds::JOB,
        kinds::CRON_JOB,
        kinds::CLUSTER_ROLE,
        kinds::CLUSTER_ROLE_BINDING,
        kinds::ROLE,
        kinds::ROLE_BINDING,
        kinds::INGRESS,
        kinds::NETWORK_POLICY,
        kinds::LIMIT_RANGE,
        kinds::RESOURCE_QUOTA,
        kinds::POD_DISRUPTION_BUDGET,
        kinds::HORIZONTAL_POD_AUTOSCALER,
        kinds::PRIORITY_CLASS,
        kinds::SERVICE_MONITOR,
        kinds::STORAGE_CLASS,
        kinds::CUSTOM_RESOURCE_DEFINITION,
    ]
    .into_iter()
    .find(|k| k.kind == kind)
    .unwrap_or(GroupKind::new("example.com", kind))
}

mod discovery_waits {
    use super::*;
    use crate::cluster::fake_api::{FakeApi, TWO_VERSION_GROUP};
    use crate::manifest::types::CLUSTER_SCOPED;

    const CRD_GROUP: &str = "apiextensions.k8s.io";
    /// The tests run on a paused tokio clock, so the deploy's own timeout
    /// costs no real time.
    const TIMEOUT: Duration = DEFAULT_TIMEOUT;

    /// An established CRD that defines `kind` in `group`.
    fn crd(name: &str, group: &str, kind: &str) -> Value {
        json!({
            "apiVersion": "apiextensions.k8s.io/v1",
            "kind": "CustomResourceDefinition",
            "metadata": { "name": name },
            "spec": {
                "group": group,
                "names": { "kind": kind },
                "versions": [{ "name": "v1", "served": true }],
            },
            "status": { "conditions": [{ "type": "Established", "status": "True" }] },
        })
    }

    async fn wait_for_crd(api: &FakeApi, name: &str) -> ReadinessResult {
        wait_for_crd_within(api, name, TIMEOUT).await
    }

    async fn wait_for_crd_within(api: &FakeApi, name: &str, timeout: Duration) -> ReadinessResult {
        let ar = ApiResource {
            group: CRD_GROUP.into(),
            version: "v1".into(),
            api_version: "apiextensions.k8s.io/v1".into(),
            kind: "CustomResourceDefinition".into(),
            plural: "customresourcedefinitions".into(),
        };
        let rid = ResourceId {
            group: CRD_GROUP.into(),
            kind: "CustomResourceDefinition".into(),
            namespace: CLUSTER_SCOPED.into(),
            name: name.into(),
        };
        wait_for_ready(
            &api.client(),
            &ar,
            &Scope::Cluster,
            &rid,
            Changes::default(),
            timeout,
            &CancelToken::new(),
            |_| {},
        )
        .await
        .unwrap()
    }

    /// A timeout over five minutes gives an object that long, also when it
    /// shows no progress for more than five minutes.
    #[tokio::test(start_paused = true)]
    async fn a_timeout_over_five_minutes_is_waited_out() {
        let name = format!("gizmos.{TWO_VERSION_GROUP}");
        let mut slow = crd(&name, TWO_VERSION_GROUP, "Gizmo");
        slow["status"]["conditions"][0]["status"] = json!("False");
        let api = FakeApi::new([slow]);
        let (later, slow) = (api.clone(), name.clone());
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(14 * 60)).await;
            later.patch_object("CustomResourceDefinition", &slow, |crd| {
                crd["status"]["conditions"][0]["status"] = json!("True");
            });
        });
        let started = tokio::time::Instant::now();
        let result = wait_for_crd_within(&api, &name, Duration::from_secs(15 * 60)).await;
        assert_eq!(result, ReadinessResult::Ready);
        assert!(started.elapsed() >= Duration::from_secs(14 * 60));
    }

    /// A deploy waiting for an object being deleted fails at once, because
    /// the object will be gone, and the message names the finalizer.
    #[tokio::test(start_paused = true)]
    async fn waiting_for_an_object_being_deleted_fails_at_once() {
        let mut gone_soon = crd("widgets.example.com", "example.com", "Widget");
        gone_soon["metadata"]["deletionTimestamp"] = json!("2026-11-24T15:54:00Z");
        gone_soon["metadata"]["finalizers"] = json!(["customresourcecleanup.apiextensions.k8s.io"]);
        let api = FakeApi::new([gone_soon]);
        let start = tokio::time::Instant::now();
        let result = wait_for_crd(&api, "widgets.example.com").await;
        assert_eq!(start.elapsed(), Duration::ZERO);
        let ReadinessResult::Failed { message, .. } = result else {
            panic!("expected a failure, got {result:?}");
        };
        assert!(
            message
                .contains("being deleted, waiting for customresourcecleanup.apiextensions.k8s.io"),
            "{message}"
        );
    }

    fn import(kind: &str, api_version: &str, name: &str) -> ImportTarget {
        ImportTarget {
            kind: kind.into(),
            api_version: api_version.into(),
            name: name.into(),
            namespace: None,
            expected_keys: Vec::new(),
            served_versions: vec!["v1".into()],
            existence_only: false,
        }
    }

    async fn wait_for_import(api: &FakeApi, target: &ImportTarget) -> ReadinessResult {
        wait_for_import_target(&api.client(), target, TIMEOUT, &CancelToken::new(), |_| {})
            .await
            .unwrap()
    }

    #[tokio::test(start_paused = true)]
    async fn a_crd_whose_kind_discovery_serves_is_ready() {
        let name = format!("gizmos.{TWO_VERSION_GROUP}");
        let api = FakeApi::new([crd(&name, TWO_VERSION_GROUP, "Gizmo")]);
        assert_eq!(wait_for_crd(&api, &name).await, ReadinessResult::Ready);
    }

    /// An established CRD whose kind discovery never serves times out with
    /// a message that says what it waited for.
    #[tokio::test(start_paused = true)]
    async fn a_crd_waits_until_discovery_serves_its_kind() {
        let api = FakeApi::new([crd("widgets.example.com", "example.com", "Widget")]);
        let result = wait_for_crd(&api, "widgets.example.com").await;
        let ReadinessResult::TimedOut { message, .. } = result else {
            panic!("expected a timeout, got {result:?}");
        };
        assert!(message.contains(CRD_AWAITING_DISCOVERY), "{message}");
    }

    #[tokio::test(start_paused = true)]
    async fn an_imported_crd_is_ready_once_discovery_serves_its_kind() {
        let name = format!("gizmos.{TWO_VERSION_GROUP}");
        let api = FakeApi::new([crd(&name, TWO_VERSION_GROUP, "Gizmo")]);
        let target = import("CustomResourceDefinition", "apiextensions.k8s.io/v1", &name);
        assert_eq!(wait_for_import(&api, &target).await, ReadinessResult::Ready);
    }

    /// A Service without a ready endpoint holds the deploy, unless its import
    /// asks only that it exists. A missing one holds the deploy either way.
    #[tokio::test(start_paused = true)]
    async fn an_import_can_ask_only_that_its_object_exists() {
        let service = json!({
            "apiVersion": "v1",
            "kind": "Service",
            "metadata": { "name": "broker", "namespace": "queue" },
        });
        let target = |existence_only| ImportTarget {
            namespace: Some("queue".into()),
            existence_only,
            ..import("Service", "v1", "broker")
        };
        let api = FakeApi::new([service]);
        let ready = wait_for_import(&api, &target(false)).await;
        assert!(
            matches!(ready, ReadinessResult::TimedOut { .. }),
            "{ready:?}"
        );
        assert_eq!(
            wait_for_import(&api, &target(true)).await,
            ReadinessResult::Ready
        );
        let missing = wait_for_import(&FakeApi::new([]), &target(true)).await;
        assert!(
            matches!(missing, ReadinessResult::TimedOut { .. }),
            "{missing:?}"
        );
    }

    /// An import of a kind discovery does not serve waits for discovery and
    /// never requests a resource path made up from the kind's name.
    #[tokio::test(start_paused = true)]
    async fn an_import_of_an_unserved_kind_waits_for_discovery() {
        let api = FakeApi::new([]);
        let target = import("Widget", "example.com/v1", "w");
        let result = wait_for_import(&api, &target).await;
        assert!(
            matches!(result, ReadinessResult::TimedOut { .. }),
            "{result:?}"
        );
        assert!(
            !api.requests().iter().any(|r| r.contains("widget")),
            "{:?}",
            api.requests()
        );
    }
}

/// The declaration a running KubeVirt VirtualMachine carries: KubeVirt
/// reports in `status.observedGeneration` the generation the running
/// instance started from, and in `status.desiredGeneration` the generation
/// virt-controller has processed.
const RUNNING_VM_RULE: &str = r#"{"path":"/status/printableStatus","equals":"Running","observedGeneration":"/status/desiredGeneration","pendingRestart":{"condition":{"type":"RestartRequired","status":"True"},"hint":"Restart the VM with `virtctl restart <name>` to apply the change."}}"#;

const RESTART_REQUIRED_MESSAGE: &str =
    "a non-live-updatable field was changed in the template spec";

fn running_vm(generation: i64, desired: i64, conditions: Value) -> DynamicObject {
    with_generation(
        make_annotated_obj(
            RUNNING_VM_RULE,
            json!({"status": {
                "printableStatus": "Running",
                "observedGeneration": 1,
                "desiredGeneration": desired,
                "conditions": conditions,
            }}),
        ),
        generation,
    )
}

fn restart_required() -> Value {
    json!([{
        "type": "RestartRequired",
        "status": "True",
        "message": RESTART_REQUIRED_MESSAGE,
    }])
}

// The two new keys parse, and an annotation without them reads the
// conventional field and declares no restart state.
#[test]
fn declared_readiness_parses_generation_field_and_pending_restart() {
    let parsed =
        declared_readiness(&make_annotated_obj(RUNNING_VM_RULE, json!({}))).expect("parses");
    assert_eq!(
        parsed.generation,
        GenerationField::Declared("/status/desiredGeneration".into())
    );
    assert_eq!(
        parsed.pending_restart,
        Some(PendingRestartRule {
            state: PendingState::Condition {
                condition_type: "RestartRequired".into(),
                status: "True".into(),
                reason: None,
            },
            hint: Some("Restart the VM with `virtctl restart <name>` to apply the change.".into()),
            message: Vec::new(),
        })
    );

    let none =
        r#"{"path":"/status/printableStatus","equals":"Stopped","observedGeneration":false}"#;
    let parsed = declared_readiness(&make_annotated_obj(none, json!({}))).expect("parses");
    assert_eq!(parsed.generation, GenerationField::None);

    let parsed = declared_readiness(&make_annotated_obj(VM_RULE, json!({}))).expect("parses");
    assert_eq!(parsed.generation, GenerationField::default());
    assert_eq!(parsed.pending_restart, None);
}

// A malformed observedGeneration makes the annotation unreadable, as a
// malformed ready rule does, so Kix never reads a field the package did not
// name. A malformed pendingRestart is dropped on its own.
#[test]
fn declared_readiness_malformed_generation_keys() {
    for bad in [
        r#"{"path":"/status/x","equals":"y","observedGeneration":true}"#,
        r#"{"path":"/status/x","equals":"y","observedGeneration":"status.gen"}"#,
        r#"{"path":"/status/x","equals":"y","observedGeneration":3}"#,
    ] {
        assert!(
            declared_readiness(&make_annotated_obj(bad, json!({}))).is_none(),
            "{bad}"
        );
    }
    for bad in [
        r#"{"path":"/status/x","equals":"y","pendingRestart":"RestartRequired"}"#,
        r#"{"path":"/status/x","equals":"y","pendingRestart":{"condition":{"type":"RestartRequired"}}}"#,
        r#"{"path":"/status/x","equals":"y","pendingRestart":{"path":"/status/x"}}"#,
        r#"{"path":"/status/x","equals":"y","pendingRestart":{"path":"/status/x","equals":"z","hint":1}}"#,
    ] {
        let parsed = declared_readiness(&make_annotated_obj(bad, json!({}))).expect("parses");
        assert_eq!(parsed.pending_restart, None, "{bad}");
        assert!(matches!(parsed.ready, ReadyRule::Path { .. }));
    }
}

// A rule that names another field waits on that field and ignores
// status.observedGeneration. This is the VM shape seen on kind after an
// edit of a running VM: generation 3, observedGeneration 1 (the generation
// the running instance started from), desiredGeneration 3.
#[test]
fn declared_generation_field_replaces_observed_generation() {
    let current = running_vm(3, 3, json!([]));
    assert!(check_readiness(&current, gk("VirtualMachine")));
    assert!(!readiness_message(&current, gk("VirtualMachine")).contains("observed generation"));

    let behind = running_vm(3, 2, json!([]));
    assert!(!check_readiness(&behind, gk("VirtualMachine")));
    let msg = readiness_message(&behind, gk("VirtualMachine"));
    assert!(msg.ends_with("observed generation 2 of 3"), "got: {msg}");

    // The same object under the default field waits on observedGeneration 1.
    let default = with_generation(
        make_annotated_obj(
            r#"{"path":"/status/printableStatus","equals":"Running"}"#,
            json!({"status": {"printableStatus": "Running", "observedGeneration": 1, "desiredGeneration": 3}}),
        ),
        3,
    );
    assert!(!check_readiness(&default, gk("VirtualMachine")));
}

// `false` says the kind reports no generation, so no status is stale. A
// stopped VM keeps the generations from when it last ran.
#[test]
fn declared_generation_field_false_imposes_no_wait() {
    let rule =
        r#"{"path":"/status/printableStatus","equals":"Stopped","observedGeneration":false}"#;
    let stopped = with_generation(
        make_annotated_obj(
            rule,
            json!({"status": {"printableStatus": "Stopped", "observedGeneration": 1, "desiredGeneration": 2}}),
        ),
        5,
    );
    assert!(check_readiness(&stopped, gk("VirtualMachine")));
    assert!(!readiness_message(&stopped, gk("VirtualMachine")).contains("observed generation"));
    assert!(declared_pending_restart_now(&stopped).is_none());

    // The not-equals and condition forms follow the same field.
    let not_equals = r#"{"path":"/status/phase","notEquals":"Failed","observedGeneration":false}"#;
    let obj = with_generation(
        make_annotated_obj(not_equals, json!({"status": {"observedGeneration": 1}})),
        2,
    );
    assert!(check_readiness(&obj, gk("Widget")));

    let condition = r#"{"condition":{"type":"Ready","status":"True"},"observedGeneration":false}"#;
    let obj = with_generation(
        make_annotated_obj(
            condition,
            json!({"status": {"observedGeneration": 1, "conditions": [{"type": "Ready", "status": "True"}]}}),
        ),
        2,
    );
    assert!(check_readiness(&obj, gk("Widget")));

    // A condition's own observedGeneration still comes first.
    let own = with_generation(
        make_annotated_obj(
            condition,
            json!({"status": {"conditions": [{"type": "Ready", "status": "True", "observedGeneration": 1}]}}),
        ),
        2,
    );
    assert!(!check_readiness(&own, gk("Widget")));
}

// RestartRequired=True on a running VM whose status is current gives the
// pending-restart report with KubeVirt's message and the package's hint.
#[test]
fn declared_pending_restart_reports_on_a_current_ready_resource() {
    let vm = running_vm(3, 3, restart_required());
    assert!(check_readiness(&vm, gk("VirtualMachine")));
    assert_eq!(
        declared_pending_restart_now(&vm).as_deref(),
        Some(
            "its controller set RestartRequired=True (a non-live-updatable field was changed in the template spec), so the running workload keeps the previous spec until it restarts. Restart the VM with `virtctl restart <name>` to apply the change."
        )
    );

    // No condition, or the condition in another state, is plain ready.
    assert!(declared_pending_restart_now(&running_vm(3, 3, json!([]))).is_none());
    let cleared = running_vm(
        3,
        3,
        json!([{"type": "RestartRequired", "status": "False"}]),
    );
    assert!(declared_pending_restart_now(&cleared).is_none());
}

// With a stale desiredGeneration, virt-controller has not processed the
// spec, so the VM is not ready and no restart is reported yet.
#[test]
fn declared_pending_restart_waits_for_a_stale_status() {
    let vm = running_vm(3, 2, restart_required());
    assert!(!check_readiness(&vm, gk("VirtualMachine")));
    assert!(declared_pending_restart_now(&vm).is_none());
}

// The path form quotes the values at its message pointers, and the report
// ends with a generic next step when the package gives no hint.
#[test]
fn declared_pending_restart_path_form() {
    let rule = r#"{"path":"/status/phase","equals":"Ready","pendingRestart":{"path":"/status/restartPending","equals":"true","message":["/status/restartReason"]}}"#;
    let obj = with_generation(
        make_annotated_obj(
            rule,
            json!({"status": {"phase": "Ready", "observedGeneration": 4, "restartPending": true, "restartReason": "config changed."}}),
        ),
        4,
    );
    assert!(check_readiness(&obj, gk("Widget")));
    assert_eq!(
        declared_pending_restart_now(&obj).as_deref(),
        Some(
            "its controller set status.restartPending=true (config changed), so the running workload keeps the previous spec until it restarts. Restart it to apply the change."
        )
    );
}

// A failed entry is confirmed by the declared field.
#[test]
fn declared_failure_follows_the_generation_field() {
    let rule = r#"{"path":"/status/printableStatus","equals":"Running","observedGeneration":"/status/desiredGeneration","failed":[{"path":"/status/printableStatus","equals":"ErrorUnschedulable"}]}"#;
    let obj = |desired: i64| {
        with_generation(
            make_annotated_obj(
                rule,
                json!({"status": {"printableStatus": "ErrorUnschedulable", "observedGeneration": 1, "desiredGeneration": desired}}),
            ),
            3,
        )
    };
    let failure = declared_failure(&obj(3), gk("VirtualMachine"), None).expect("matches");
    assert!(failure.confirmed);
    assert!(declared_failure(&obj(2), gk("VirtualMachine"), None).is_none());
}

// The status counts as progress wherever it changes, except for its times.
#[test]
fn progress_fingerprint_follows_the_status_without_its_times() {
    let fp = |status: Value| {
        let obj = make_obj(json!({"metadata": {"name": "demo"}, "status": status}));
        progress_fingerprint(&obj, gk("Gizmo"), &[])
    };
    let before = fp(json!({
        "phase": "Running",
        "lastSeen": "2026-12-29T10:35:00Z",
        "conditions": [{"type": "Synced", "lastTransitionTime": "2026-12-29T10:35:00Z"}],
        "checks": ["2026-12-29T10:35:00.123456789+01:00"],
    }));
    let later = fp(json!({
        "phase": "Running",
        "lastSeen": "2026-12-29T10:36:00Z",
        "conditions": [{"type": "Synced", "lastTransitionTime": "2026-12-29T10:36:00Z"}],
        "checks": ["2026-12-29T10:36:00.123456789+01:00"],
    }));
    assert_eq!(before, later);
    let moved = fp(json!({
        "phase": "Running",
        "updated": 1,
        "conditions": [{"type": "Synced"}],
        "checks": [],
    }));
    assert_ne!(before, moved);
}

mod custom_resource_waits {
    use super::*;
    use crate::cluster::fake_api::{FakeApi, TWO_VERSION_GROUP};

    /// A Gizmo that Kix wrote, with the running-VM declaration and the given
    /// status.
    fn gizmo(generation: i64, status: Value) -> Value {
        json!({
            "apiVersion": format!("{TWO_VERSION_GROUP}/v1"),
            "kind": "Gizmo",
            "metadata": {
                "name": "demo",
                "namespace": "default",
                "generation": generation,
                "annotations": { keys::READINESS: RUNNING_VM_RULE },
                "managedFields": [{
                    "manager": crate::cluster::field_manager::LEGACY,
                    "operation": "Apply",
                }],
            },
            "status": status,
        })
    }

    async fn wait(api: &FakeApi) -> ReadinessResult {
        let ar = ApiResource {
            group: TWO_VERSION_GROUP.into(),
            version: "v1".into(),
            api_version: format!("{TWO_VERSION_GROUP}/v1"),
            kind: "Gizmo".into(),
            plural: "gizmos".into(),
        };
        let rid = ResourceId {
            group: TWO_VERSION_GROUP.into(),
            kind: "Gizmo".into(),
            namespace: "default".into(),
            name: "demo".into(),
        };
        wait_for_ready(
            &api.client(),
            &ar,
            &Scope::Namespaced,
            &rid,
            Changes::default(),
            DEFAULT_TIMEOUT,
            &CancelToken::new(),
            |_| {},
        )
        .await
        .unwrap()
    }

    // The deploy ends with a pending restart for a current resource in the
    // declared state, where it used to wait on observedGeneration until it
    // timed out.
    #[tokio::test(start_paused = true)]
    async fn a_declared_pending_restart_ends_the_wait() {
        let api = FakeApi::new([gizmo(
            3,
            json!({
                "printableStatus": "Running",
                "observedGeneration": 1,
                "desiredGeneration": 3,
                "conditions": restart_required(),
            }),
        )]);
        let ReadinessResult::ReadyPendingRestart { stale, message } = wait(&api).await else {
            panic!("expected a pending restart");
        };
        assert_eq!(stale, None);
        assert!(message.contains(RESTART_REQUIRED_MESSAGE), "{message}");
    }

    #[tokio::test(start_paused = true)]
    async fn a_current_resource_without_the_state_is_ready() {
        let api = FakeApi::new([gizmo(
            3,
            json!({"printableStatus": "Running", "observedGeneration": 1, "desiredGeneration": 3}),
        )]);
        assert_eq!(wait(&api).await, ReadinessResult::Ready);
    }

    #[tokio::test(start_paused = true)]
    async fn a_stale_resource_keeps_waiting() {
        let api = FakeApi::new([gizmo(
            3,
            json!({
                "printableStatus": "Running",
                "observedGeneration": 1,
                "desiredGeneration": 2,
                "conditions": restart_required(),
            }),
        )]);
        let result = wait(&api).await;
        let ReadinessResult::TimedOut { message, .. } = &result else {
            panic!("expected a timeout, got {result:?}");
        };
        assert!(message.contains("observed generation 2 of 3"), "{message}");
    }

    /// Change the status of `demo` at each of these seconds after now.
    fn change_status_at(
        api: &FakeApi,
        seconds: impl IntoIterator<Item = u64>,
        change: impl Fn(u64, &mut Value) + Send + 'static,
    ) {
        let api = api.clone();
        let seconds: Vec<u64> = seconds.into_iter().collect();
        tokio::spawn(async move {
            let start = tokio::time::Instant::now();
            for at in seconds {
                tokio::time::sleep_until(start + Duration::from_secs(at)).await;
                api.patch_object("Gizmo", "demo", |g| change(at, &mut g["status"]));
            }
        });
    }

    /// An operator that replaces two replicas one after the other keeps the
    /// compared word and the observed generation until both are done, which
    /// takes longer than the idle budget. It counts each finished replica in
    /// another field.
    #[tokio::test(start_paused = true)]
    async fn a_rolling_update_that_counts_its_replicas_is_not_idle() {
        let mut updating = gizmo(
            7,
            json!({"status": "InProgress", "observedGeneration": 6, "hosts": 2}),
        );
        updating["metadata"]["annotations"][keys::READINESS] =
            json!(r#"{"path":"/status/status","equals":"Completed"}"#);
        let api = FakeApi::new([updating]);
        change_status_at(&api, [125, 230], |at, status| {
            if at == 125 {
                status["hostsCompleted"] = json!(1);
            } else {
                *status = json!({
                    "status": "Completed",
                    "observedGeneration": 7,
                    "hosts": 2,
                    "hostsCompleted": 2,
                });
            }
        });
        let started = tokio::time::Instant::now();
        assert_eq!(wait(&api).await, ReadinessResult::Ready);
        assert!(started.elapsed() > DEFAULT_TIMEOUT);
    }

    /// Return how a wait for a Gizmo ends when its controller writes `value`
    /// to its status every ten seconds and never gets further.
    async fn wait_while_status_ticks(value: fn(u64) -> Value) -> (Duration, String) {
        let api = FakeApi::new([gizmo(
            3,
            json!({"printableStatus": "Starting", "desiredGeneration": 3}),
        )]);
        change_status_at(&api, (0..600).step_by(10), move |at, status| {
            status["tick"] = value(at);
        });
        match wait(&api).await {
            ReadinessResult::TimedOut { elapsed, message } => (elapsed, message),
            other => panic!("expected a timeout, got {other:?}"),
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_status_whose_time_alone_changes_is_idle() {
        let (elapsed, message) = wait_while_status_ticks(|at| {
            json!(format!("2026-12-29T10:{:02}:{:02}Z", at / 60, at % 60))
        })
        .await;
        // The first write adds the field, so the idle budget may start one
        // poll late.
        assert!(
            elapsed <= DEFAULT_TIMEOUT + Duration::from_secs(4),
            "{elapsed:?}"
        );
        assert!(message.contains("no readiness progress for"), "{message}");
    }

    /// A counter that never stops keeps the wait from being idle, so the
    /// total limit ends it.
    #[tokio::test(start_paused = true)]
    async fn a_status_that_never_settles_ends_at_the_total_limit() {
        let (elapsed, message) = wait_while_status_ticks(|at| json!(at)).await;
        assert_eq!(elapsed.as_secs(), 300);
        assert!(
            message.contains("still not ready after 300s in total"),
            "{message}"
        );
    }
}

/// Ask for the pending-restart report of an object this deploy left as it was.
fn declared_pending_restart_now(obj: &DynamicObject) -> Option<String> {
    declared_pending_restart(obj, None)
}

// A declared generation field that the status does not carry yet means the
// controller has not acted on the spec, so the deploy waits and says what
// it waits for. The default field keeps imposing no wait while absent.
#[test]
fn declared_generation_field_absent_waits() {
    let vm = with_generation(
        make_annotated_obj(
            RUNNING_VM_RULE,
            json!({"status": {"printableStatus": "Running", "observedGeneration": 1}}),
        ),
        3,
    );
    assert!(!check_readiness(&vm, gk("VirtualMachine")));
    let msg = readiness_message(&vm, gk("VirtualMachine"));
    assert!(
        msg.ends_with("no status.desiredGeneration yet"),
        "got: {msg}"
    );
    assert!(declared_pending_restart_now(&vm).is_none());

    // An object without metadata.generation imposes no wait.
    let mut no_generation = vm.clone();
    no_generation.metadata.generation = None;
    assert!(check_readiness(&no_generation, gk("VirtualMachine")));

    let default = with_generation(
        make_annotated_obj(
            r#"{"path":"/status/printableStatus","equals":"Running"}"#,
            json!({"status": {"printableStatus": "Running"}}),
        ),
        3,
    );
    assert!(check_readiness(&default, gk("VirtualMachine")));
}

// Without a generation to compare, a pending-restart condition that changed
// before this deploy's apply describes the previous spec and is not reported.
// One that changed after it, or any match on an object the deploy left as it
// was, is.
#[test]
fn declared_pending_restart_without_generation_uses_the_transition_time() {
    let rule = r#"{"path":"/status/phase","equals":"Ready","observedGeneration":false,"pendingRestart":{"condition":{"type":"RestartRequired","status":"True"}}}"#;
    let obj = with_generation(
        make_annotated_obj(
            rule,
            json!({"status": {"phase": "Ready", "conditions": [{
                "type": "RestartRequired",
                "status": "True",
                "lastTransitionTime": "2026-11-18T10:00:00Z",
            }]}}),
        ),
        4,
    );
    let at = |t: &str| Some(t.parse::<DateTime<Utc>>().unwrap());
    assert!(check_readiness(&obj, gk("Widget")));
    assert!(declared_pending_restart(&obj, at("2026-11-18T10:05:00Z")).is_none());
    assert!(declared_pending_restart(&obj, at("2026-11-18T09:55:00Z")).is_some());
    assert!(declared_pending_restart(&obj, None).is_some());

    // A generation that is known decides on its own.
    let known = running_vm(
        3,
        3,
        json!([{
            "type": "RestartRequired",
            "status": "True",
            "lastTransitionTime": "2026-11-18T10:00:00Z",
        }]),
    );
    assert!(declared_pending_restart(&known, at("2026-11-18T10:05:00Z")).is_some());
}

fn pod(name: &str, revision: &str, status: Value) -> Value {
    json!({
        "apiVersion": "v1",
        "kind": "Pod",
        "metadata": {
            "name": name,
            "namespace": "demo",
            "labels": {"app": "hello", "controller-revision-hash": revision},
        },
        "status": status,
    })
}

fn ready_pod_status() -> Value {
    json!({
        "phase": "Running",
        "conditions": [
            {"type": "PodScheduled", "status": "True"},
            {"type": "Ready", "status": "True"},
        ],
        "containerStatuses": [{"name": "app", "ready": true, "state": {"running": {}}}],
    })
}

fn unschedulable_pod_status() -> Value {
    json!({
        "phase": "Pending",
        "conditions": [{
            "type": "PodScheduled",
            "status": "False",
            "reason": "Unschedulable",
            "message": "0/2 nodes are available: 1 Insufficient cpu.",
        }],
    })
}

fn rollout_pods(current: &[Value], held: Option<&str>) -> terminal::RolloutPods {
    terminal::RolloutPods {
        current: current.to_vec(),
        held: held.map(str::to_string),
        exact: true,
    }
}

/// A rollout stuck on a pod the scheduler cannot place: the Deployment
/// counts one new and one old pod as ready, and the description counts only
/// the pods of the new revision and quotes the scheduler. Without its pods,
/// the description falls back to the object's counts.
#[test]
fn a_rollout_description_counts_updated_pods_and_quotes_the_scheduler() {
    let deployment = make_obj_gen(
        3,
        json!({
            "spec": {"replicas": 2},
            "status": {
                "observedGeneration": 3,
                "replicas": 3,
                "readyReplicas": 2,
                "availableReplicas": 2,
                "updatedReplicas": 2,
            }
        }),
    );
    let pods = [
        pod("hello-new-a", "new", ready_pod_status()),
        pod("hello-new-b", "new", unschedulable_pod_status()),
    ];
    let describe = |pods: Option<&terminal::RolloutPods>, kind| {
        terminal::rollout_not_ready_reason(&deployment, gk(kind), pods)
    };
    assert_eq!(
        describe(Some(&rollout_pods(&pods, None)), "Deployment"),
        "1/2 updated pods ready, 1 old pod still running; \
         pod hello-new-b cannot be scheduled: 0/2 nodes are available: 1 Insufficient cpu."
    );
    let both_ready = [
        pod("hello-new-a", "new", ready_pod_status()),
        pod("hello-new-b", "new", ready_pod_status()),
    ];
    assert_eq!(
        describe(Some(&rollout_pods(&both_ready, None)), "Deployment"),
        "2/2 updated pods ready, 1 old pod still running"
    );
    assert_eq!(
        describe(Some(&rollout_pods(&[], None)), "Deployment"),
        "0/2 updated pods ready, 1 old pod still running"
    );
    assert_eq!(
        describe(None, "Deployment"),
        not_ready_reason(&deployment, gk("Deployment"))
    );
    assert_eq!(
        describe(Some(&rollout_pods(&pods, None)), "Job"),
        not_ready_reason(&deployment, gk("Job"))
    );
}

/// When every updated pod is ready and the workload still waits for
/// `minReadySeconds`, the description gives the available count.
#[test]
fn a_rollout_description_shows_pods_waiting_for_min_ready_seconds() {
    let deployment = make_obj_gen(
        3,
        json!({
            "spec": {"replicas": 2, "minReadySeconds": 30},
            "status": {
                "observedGeneration": 3,
                "replicas": 2,
                "readyReplicas": 2,
                "availableReplicas": 0,
                "updatedReplicas": 2,
            }
        }),
    );
    let pods = [
        pod("hello-new-a", "new", ready_pod_status()),
        pod("hello-new-b", "new", ready_pod_status()),
    ];
    assert_eq!(
        terminal::rollout_not_ready_reason(
            &deployment,
            gk("Deployment"),
            Some(&rollout_pods(&pods, None))
        ),
        "2/2 updated pods ready, 2 ready pods not yet available (minReadySeconds: 30)"
    );
}

/// A Deployment mid-rollout with `maxSurge: 2`: both old pods are still
/// available, and both updated pods are ready but still wait out
/// `minReadySeconds`. `availableReplicas` and `updatedReplicas` both reach
/// the desired count, but the Deployment is not ready while it still runs old
/// pods. The description counts the ready pods that are not yet available
/// without saying which revision they belong to.
#[test]
fn a_rollout_whose_available_pods_are_old_is_not_ready() {
    let deployment = |total: i64, ready: i64, available: i64| {
        make_obj_gen(
            3,
            json!({
                "spec": {"replicas": 2, "minReadySeconds": 30},
                "status": {
                    "observedGeneration": 3,
                    "replicas": total,
                    "readyReplicas": ready,
                    "availableReplicas": available,
                    "updatedReplicas": 2,
                }
            }),
        )
    };
    let mid_rollout = deployment(4, 4, 2);
    assert!(!check_readiness(&mid_rollout, gk("Deployment")));
    let pods = [
        pod("hello-new-a", "new", ready_pod_status()),
        pod("hello-new-b", "new", ready_pod_status()),
    ];
    assert_eq!(
        terminal::rollout_not_ready_reason(
            &mid_rollout,
            gk("Deployment"),
            Some(&rollout_pods(&pods, None))
        ),
        "2/2 updated pods ready, 2 old pods still running, 2 ready pods not yet available (minReadySeconds: 30)"
    );
    // Once the updated pods are available, the controller removes the old
    // ones, and the Deployment is ready.
    assert!(check_readiness(&deployment(2, 2, 2), gk("Deployment")));
}

/// A StatefulSet held back by a pod of another revision says so while the
/// deploy still waits, beside its counts.
#[test]
fn a_held_statefulset_is_described_at_once() {
    let sts = statefulset(json!({}), "hello-good");
    let held = terminal::statefulset_held_pods(
        &sts,
        &[pod("hello-0", "hello-bad", crash_looping_pod_status())],
    );
    let described = terminal::rollout_not_ready_reason(
        &sts,
        gk("StatefulSet"),
        Some(&rollout_pods(&[], held.as_deref())),
    );
    assert!(
        described.starts_with("0/1 updated pods ready. Pod hello-0 is not ready"),
        "{described}"
    );
}

#[test]
fn a_pod_that_is_not_ready_says_why() {
    let waiting = pod(
        "p",
        "r",
        json!({
            "phase": "Pending",
            "conditions": [{"type": "PodScheduled", "status": "True"}],
            "containerStatuses": [{
                "name": "app",
                "ready": false,
                "state": {"waiting": {"reason": "ContainerCreating"}},
            }],
        }),
    );
    assert_eq!(
        terminal::pod_not_ready_reason(&waiting).as_deref(),
        Some("pod p/app is waiting: ContainerCreating")
    );
    let probing = pod(
        "p",
        "r",
        json!({
            "phase": "Running",
            "conditions": [{"type": "Ready", "status": "False"}],
            "containerStatuses": [{"name": "app", "ready": false, "state": {"running": {}}}],
        }),
    );
    assert_eq!(
        terminal::pod_not_ready_reason(&probing).as_deref(),
        Some("pod p/app is running, but its readiness probe has not passed")
    );
    assert_eq!(
        terminal::pod_not_ready_reason(&pod("p", "r", ready_pod_status())),
        None
    );
}

fn statefulset(spec_extra: Value, update_revision: &str) -> DynamicObject {
    let mut spec = json!({"replicas": 1, "selector": {"matchLabels": {"app": "hello"}}});
    if let (Some(spec), Some(extra)) = (spec.as_object_mut(), spec_extra.as_object()) {
        spec.extend(extra.clone());
    }
    let mut obj = make_obj_gen(
        5,
        json!({
            "apiVersion": "apps/v1",
            "kind": "StatefulSet",
            "spec": spec,
            "status": {
                "observedGeneration": 5,
                "replicas": 1,
                "readyReplicas": 0,
                "availableReplicas": 0,
                "updatedReplicas": 0,
                "currentRevision": update_revision,
                "updateRevision": update_revision,
            }
        }),
    );
    obj.metadata.namespace = Some("demo".into());
    obj
}

fn crash_looping_pod_status() -> Value {
    json!({
        "phase": "Running",
        "conditions": [{"type": "Ready", "status": "False"}],
        "containerStatuses": [{
            "name": "app",
            "ready": false,
            "restartCount": 9,
            "state": {"waiting": {"reason": "CrashLoopBackOff"}},
        }],
    })
}

/// A StatefulSet whose template was reverted to a good revision keeps its
/// crash-looping pod on the bad one, because with OrderedReady the
/// controller replaces no pod while one is not ready. The message names the
/// pod and the command that frees it.
#[test]
fn a_statefulset_names_the_pod_that_holds_back_its_rollout() {
    let sts = statefulset(json!({}), "hello-good");
    let held = [pod("hello-0", "hello-bad", crash_looping_pod_status())];
    let message = terminal::statefulset_held_pods(&sts, &held).expect("a held pod");
    assert!(
        message.starts_with(
            "Pod hello-0 is not ready and is still on revision hello-bad (current revision: hello-good)."
        ),
        "{message}"
    );
    assert!(
        message.ends_with("kubectl delete pod -n demo hello-0"),
        "{message}"
    );

    // A pod of the old revision that is ready does not block the controller,
    // which replaces it in turn.
    let replaceable = [pod("hello-0", "hello-bad", ready_pod_status())];
    assert_eq!(terminal::statefulset_held_pods(&sts, &replaceable), None);
    // A pod of the current revision that is not ready is the rollout itself.
    let current = [pod("hello-0", "hello-good", crash_looping_pod_status())];
    assert_eq!(terminal::statefulset_held_pods(&sts, &current), None);
    // With Parallel pod management or OnDelete the rule does not apply.
    let parallel = statefulset(json!({"podManagementPolicy": "Parallel"}), "hello-good");
    assert_eq!(terminal::statefulset_held_pods(&parallel, &held), None);
    let on_delete = statefulset(
        json!({"updateStrategy": {"type": "OnDelete"}}),
        "hello-good",
    );
    assert_eq!(terminal::statefulset_held_pods(&on_delete, &held), None);
}

mod workload_waits {
    use super::*;
    use crate::cluster::fake_api::FakeApi;

    async fn wait(
        api: &FakeApi,
        group: &str,
        kind: &str,
        plural: &str,
        name: &str,
    ) -> ReadinessResult {
        let api_version = if group.is_empty() {
            "v1".to_string()
        } else {
            format!("{group}/v1")
        };
        let ar = ApiResource {
            group: group.into(),
            version: "v1".into(),
            api_version,
            kind: kind.into(),
            plural: plural.into(),
        };
        let rid = ResourceId {
            group: group.into(),
            kind: kind.into(),
            namespace: "demo".into(),
            name: name.into(),
        };
        wait_for_ready(
            &api.client(),
            &ar,
            &Scope::Namespaced,
            &rid,
            Changes::default(),
            DEFAULT_TIMEOUT,
            &CancelToken::new(),
            |_| {},
        )
        .await
        .unwrap()
    }

    fn lb_service(ingress: Value) -> Value {
        json!({
            "apiVersion": "v1",
            "kind": "Service",
            "metadata": {"name": "hello", "namespace": "demo"},
            "spec": {"type": "LoadBalancer"},
            "status": {"loadBalancer": ingress},
        })
    }

    #[tokio::test(start_paused = true)]
    async fn a_load_balancer_service_waits_for_its_address() {
        let api = FakeApi::new([lb_service(json!({}))]);
        let result = wait(&api, "", "Service", "services", "hello").await;
        let ReadinessResult::TimedOut { message, .. } = result else {
            panic!("expected a timeout, got {result:?}");
        };
        assert!(message.starts_with("[K1243] "), "{message}");
        assert!(message.contains("status.loadBalancer.ingress"), "{message}");
        assert!(message.contains("loadBalancer.binding"), "{message}");

        let mut classed = lb_service(json!({}));
        classed["spec"]["loadBalancerClass"] = json!("example.com/none");
        let api = FakeApi::new([classed]);
        let result = wait(&api, "", "Service", "services", "hello").await;
        let ReadinessResult::TimedOut { message, .. } = result else {
            panic!("expected a timeout, got {result:?}");
        };
        assert!(message.starts_with("[K1243] "), "{message}");
        assert!(
            message.contains("spec.loadBalancerClass \"example.com/none\"")
                && message.contains("remove spec.loadBalancerClass")
                && !message.contains("loadBalancer.binding"),
            "{message}"
        );

        let api = FakeApi::new([lb_service(json!({"ingress": [{"ip": "203.0.113.7"}]}))]);
        let result = wait(&api, "", "Service", "services", "hello").await;
        assert_eq!(result, ReadinessResult::Ready);
    }

    #[tokio::test(start_paused = true)]
    async fn an_ingress_with_a_rule_waits_for_its_address() {
        let ingress = |status: Value| {
            json!({
                "apiVersion": "networking.k8s.io/v1",
                "kind": "Ingress",
                "metadata": {
                    "name": "hello",
                    "namespace": "demo",
                    "annotations": {keys::READINESS: ADDRESS_RULE},
                    "managedFields": [{"manager": "kix/demo", "operation": "Apply"}],
                },
                "spec": {"ingressClassName": "alb"},
                "status": {"loadBalancer": status},
            })
        };
        let group = "networking.k8s.io";
        let api = FakeApi::new([ingress(json!({}))]);
        let result = wait(&api, group, "Ingress", "ingresses", "hello").await;
        let ReadinessResult::TimedOut { message, .. } = result else {
            panic!("expected a timeout, got {result:?}");
        };
        assert!(
            message.ends_with(
                "Ingress/hello: status.loadBalancer.ingress is not set yet. The ingress controller \
                 has published no address for Ingress demo/hello. Run `kubectl describe ingress -n demo hello` to see why \
                 in the Ingress's events. If the events give no reason, check that the load balancer \
                 controller for ingress class \"alb\" is running and read its log."
            ),
            "{message}"
        );

        let api = FakeApi::new([ingress(
            json!({"ingress": [{"hostname": "lb.example.com"}]}),
        )]);
        let result = wait(&api, group, "Ingress", "ingresses", "hello").await;
        assert_eq!(result, ReadinessResult::Ready);
    }

    /// A StatefulSet named `hello` with `minReadySeconds` and one pod,
    /// `hello-0`, of its current revision.
    fn min_ready_statefulset(min_ready: u64, available: i64, pod_status: Value) -> [Value; 2] {
        let mut sts = serde_json::to_value(statefulset(
            json!({"minReadySeconds": min_ready}),
            "hello-good",
        ))
        .unwrap();
        sts["metadata"]["name"] = json!("hello");
        sts["metadata"]["generation"] = json!(5);
        sts["metadata"]["uid"] = json!("sts-uid");
        let ready = i64::from(pod_ready(&json!({"status": pod_status.clone()})));
        sts["status"]["readyReplicas"] = json!(ready);
        sts["status"]["availableReplicas"] = json!(available);
        sts["status"]["updatedReplicas"] = json!(1);
        let mut pod = pod("hello-0", "hello-good", pod_status);
        pod["metadata"]["ownerReferences"] = json!([{"uid": "sts-uid"}]);
        [sts, pod]
    }

    /// A pod that is ready and waits out `minReadySeconds` is not idle. The
    /// idle budget starts once the pod is due to become available, and the
    /// timeout still names `--timeout`.
    #[tokio::test(start_paused = true)]
    async fn the_idle_budget_starts_once_ready_pods_are_due_to_be_available() {
        let api = FakeApi::new(min_ready_statefulset(400, 0, ready_pod_status()));
        let result = wait(&api, "apps", "StatefulSet", "statefulsets", "hello").await;
        let ReadinessResult::TimedOut { elapsed, message } = &result else {
            panic!("expected a timeout, got {result:?}");
        };
        let due = 400 + DEFAULT_TIMEOUT.as_secs();
        assert!(
            (Duration::from_secs(due)..Duration::from_secs(due + 3)).contains(elapsed),
            "{elapsed:?}"
        );
        let budget = DEFAULT_TIMEOUT.as_secs();
        assert!(
            message.contains(&format!(
                "(timeout {budget}s, after the pods had been ready for minReadySeconds, 400s): "
            )),
            "{message}"
        );
        assert!(
            message.ends_with(
                "StatefulSet/hello: 1/1 updated pods ready, 1 ready pod not yet available (minReadySeconds: 400). \
                 The pods have been ready for longer than minReadySeconds, but StatefulSet/hello still does not count them as available"
            ),
            "{message}"
        );
    }

    /// A pod that never becomes ready gets no extra time from
    /// `minReadySeconds`: the wait times out after `--timeout`.
    #[tokio::test(start_paused = true)]
    async fn min_ready_seconds_does_not_extend_the_wait_for_a_pod_that_is_not_ready() {
        let api = FakeApi::new(min_ready_statefulset(600, 0, unschedulable_pod_status()));
        let result = wait(&api, "apps", "StatefulSet", "statefulsets", "hello").await;
        let ReadinessResult::TimedOut { elapsed, message } = &result else {
            panic!("expected a timeout, got {result:?}");
        };
        let budget = DEFAULT_TIMEOUT.as_secs();
        assert!(
            (Duration::from_secs(budget)..Duration::from_secs(budget + 3)).contains(elapsed),
            "{elapsed:?}"
        );
        assert!(
            message.contains(&format!("(timeout {budget}s): ")),
            "{message}"
        );
    }

    /// Once the controller counts the pod as available, the StatefulSet is
    /// ready.
    #[tokio::test(start_paused = true)]
    async fn a_statefulset_is_ready_once_its_pods_are_available() {
        let api = FakeApi::new(min_ready_statefulset(30, 0, ready_pod_status()));
        let later = api.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(30)).await;
            later.patch_object("StatefulSet", "hello", |sts| {
                sts["status"]["availableReplicas"] = json!(1);
            });
        });
        let started = tokio::time::Instant::now();
        let result = wait(&api, "apps", "StatefulSet", "statefulsets", "hello").await;
        assert_eq!(result, ReadinessResult::Ready);
        assert!(started.elapsed() < Duration::from_secs(35));
    }

    /// The total limit rises by `minReadySeconds`, so a rollout that keeps
    /// moving still has time to wait it out once.
    #[tokio::test(start_paused = true)]
    async fn min_ready_seconds_raises_the_total_limit() {
        let not_ready = json!({
            "phase": "Running",
            "conditions": [{"type": "Ready", "status": "False"}],
            "containerStatuses": [{
                "name": "app",
                "ready": false,
                "restartCount": 0,
                "state": {"running": {}},
            }],
        });
        let api = FakeApi::new(min_ready_statefulset(120, 0, not_ready));
        let moving = api.clone();
        tokio::spawn(async move {
            for restarts in 1..100 {
                tokio::time::sleep(Duration::from_secs(20)).await;
                moving.patch_object("Pod", "hello-0", |pod| {
                    pod["status"]["containerStatuses"][0]["restartCount"] = json!(restarts);
                });
            }
        });
        let result = wait(&api, "apps", "StatefulSet", "statefulsets", "hello").await;
        let ReadinessResult::TimedOut { elapsed, message } = &result else {
            panic!("expected a timeout, got {result:?}");
        };
        let limit = MIN_TOTAL_LIMIT.as_secs() + 120;
        assert!(
            (Duration::from_secs(limit)..Duration::from_secs(limit + 3)).contains(elapsed),
            "{elapsed:?}"
        );
        assert!(
            message.starts_with(&format!("still not ready after {limit}s in total: ")),
            "{message}"
        );
    }

    /// The first waiting line already names the pod that holds the
    /// StatefulSet back.
    #[tokio::test(start_paused = true)]
    async fn a_held_statefulset_says_so_on_the_first_poll() {
        let mut sts = serde_json::to_value(statefulset(json!({}), "hello-good")).unwrap();
        sts["metadata"]["name"] = json!("hello");
        sts["metadata"]["generation"] = json!(5);
        sts["metadata"]["uid"] = json!("sts-uid");
        let mut held = pod("hello-0", "hello-bad", crash_looping_pod_status());
        held["metadata"]["ownerReferences"] = json!([{"uid": "sts-uid"}]);
        let api = FakeApi::new([sts, held]);
        let ar = ApiResource {
            group: "apps".into(),
            version: "v1".into(),
            api_version: "apps/v1".into(),
            kind: "StatefulSet".into(),
            plural: "statefulsets".into(),
        };
        let rid = ResourceId {
            group: "apps".into(),
            kind: "StatefulSet".into(),
            namespace: "demo".into(),
            name: "hello".into(),
        };
        let seen = std::sync::Mutex::new(Vec::<String>::new());
        let _ = wait_for_ready(
            &api.client(),
            &ar,
            &Scope::Namespaced,
            &rid,
            Changes::default(),
            DEFAULT_TIMEOUT,
            &CancelToken::new(),
            |status| seen.lock().unwrap().push(status.to_string()),
        )
        .await
        .unwrap();
        let first = seen.lock().unwrap().first().cloned().unwrap_or_default();
        assert!(
            first
                .starts_with("StatefulSet/hello: 0/1 updated pods ready. Pod hello-0 is not ready"),
            "{first}"
        );
    }

    #[tokio::test(start_paused = true)]
    async fn a_held_statefulset_times_out_with_the_pod_to_delete() {
        let mut sts = serde_json::to_value(statefulset(json!({}), "hello-good")).unwrap();
        sts["metadata"]["name"] = json!("hello");
        sts["metadata"]["generation"] = json!(5);
        sts["metadata"]["uid"] = json!("sts-uid");
        let owned = |mut pod: Value| {
            pod["metadata"]["ownerReferences"] = json!([{"uid": "sts-uid"}]);
            pod
        };
        let held = owned(pod("hello-0", "hello-bad", crash_looping_pod_status()));
        let api = FakeApi::new([sts.clone(), held]);
        let result = wait(&api, "apps", "StatefulSet", "statefulsets", "hello").await;
        let ReadinessResult::TimedOut { message, .. } = result else {
            panic!("expected a timeout, got {result:?}");
        };
        assert!(
            message.contains("Pod hello-0 is not ready and is still on revision hello-bad")
                && message.ends_with("kubectl delete pod -n demo hello-0"),
            "{message}"
        );

        let fine = owned(pod("hello-0", "hello-good", crash_looping_pod_status()));
        let mut fine_status = fine.clone();
        fine_status["status"]["containerStatuses"][0]["restartCount"] = json!(0);
        let api = FakeApi::new([sts, fine_status]);
        let result = wait(&api, "apps", "StatefulSet", "statefulsets", "hello").await;
        let ReadinessResult::TimedOut { message, .. } = result else {
            panic!("expected a timeout, got {result:?}");
        };
        assert!(!message.contains("kubectl delete pod"), "{message}");
    }
}

mod identity_rollout {
    use super::*;
    use crate::cluster::fake_api::FakeApi;

    const ROLE: &str = "arn:aws:iam::111122223333:role/worker";

    /// A StatefulSet whose current revision is `rev-2`, ready, with the
    /// IRSA variables declared.
    fn statefulset() -> Value {
        json!({
            "apiVersion": "apps/v1",
            "kind": "StatefulSet",
            "metadata": {
                "name": "worker",
                "namespace": "work",
                "generation": 2,
                "annotations": {
                    keys::CLOUD_IDENTITY_ENV: json!({
                        "description": "IAM roles for service accounts (IRSA)",
                        "env": { "AWS_ROLE_ARN": ROLE, "AWS_WEB_IDENTITY_TOKEN_FILE": null },
                        "fix": "Check the webhook."
                    }).to_string()
                }
            },
            "spec": { "replicas": 1, "selector": { "matchLabels": { "app": "worker" } } },
            "status": {
                "observedGeneration": 2,
                "replicas": 2,
                "readyReplicas": 1,
                "availableReplicas": 1,
                "updatedReplicas": 1,
                "updateRevision": "rev-2",
            }
        })
    }

    fn pod(name: &str, revision: &str, env: Value) -> Value {
        json!({
            "apiVersion": "v1",
            "kind": "Pod",
            "metadata": {
                "name": name,
                "namespace": "work",
                "labels": { "app": "worker", "controller-revision-hash": revision }
            },
            "spec": {
                "serviceAccountName": "worker",
                "containers": [{ "name": "worker", "env": env }]
            },
            "status": { "phase": "Running" }
        })
    }

    fn with_identity() -> Value {
        json!([
            { "name": "AWS_ROLE_ARN", "value": ROLE },
            { "name": "AWS_WEB_IDENTITY_TOKEN_FILE", "value": "/token" }
        ])
    }

    async fn wait(api: &FakeApi) -> ReadinessResult {
        let ar = ApiResource {
            group: "apps".into(),
            version: "v1".into(),
            api_version: "apps/v1".into(),
            kind: "StatefulSet".into(),
            plural: "statefulsets".into(),
        };
        let rid = ResourceId {
            group: "apps".into(),
            kind: "StatefulSet".into(),
            namespace: "work".into(),
            name: "worker".into(),
        };
        wait_for_ready(
            &api.client(),
            &ar,
            &Scope::Namespaced,
            &rid,
            Changes::default(),
            DEFAULT_TIMEOUT,
            &CancelToken::new(),
            |_| {},
        )
        .await
        .unwrap()
    }

    // Mid-rollout, a pod of the previous revision without the variables is
    // not judged. Only the current revision's pod is, and it has them.
    #[tokio::test(start_paused = true)]
    async fn an_old_revision_pod_is_not_judged() {
        let api = FakeApi::new([
            statefulset(),
            pod("worker-1", "rev-1", json!([])),
            pod("worker-0", "rev-2", with_identity()),
        ]);
        assert_eq!(wait(&api).await, ReadinessResult::Ready);
    }

    // A pod of the current revision without the variables fails the wait.
    #[tokio::test(start_paused = true)]
    async fn a_current_revision_pod_without_its_identity_fails() {
        let api = FakeApi::new([
            statefulset(),
            pod("worker-1", "rev-1", with_identity()),
            pod("worker-0", "rev-2", json!([])),
        ]);
        let result = wait(&api).await;
        let ReadinessResult::Failed { message, .. } = result else {
            panic!("expected a failure, got {result:?}");
        };
        assert!(
            message.starts_with("CloudIdentityNotApplied: pod worker-0"),
            "{message}"
        );
    }
}

// Crash loops when this deploy changed something the workload depends on.

/// Build pod `api-0` with uid `uid` whose container `main` is in
/// CrashLoopBackOff after `restarts` restarts.
fn crashing_pod(uid: &str, restarts: i64) -> Value {
    json!({
        "apiVersion": "v1",
        "kind": "Pod",
        "metadata": {
            "name": "api-0",
            "namespace": "default",
            "uid": uid,
            "labels": {"app": "api", "controller-revision-hash": "rev-1"}
        },
        "status": {
            "phase": "Running",
            "containerStatuses": [crashing_container("main", restarts)]
        }
    })
}

fn crashing_container(name: &str, restarts: i64) -> Value {
    json!({
        "name": name,
        "state": {"waiting": {"reason": "CrashLoopBackOff"}},
        "restartCount": restarts,
        "lastState": {"terminated": {"reason": "Error", "exitCode": 1}}
    })
}

fn noted(pods: &[Value]) -> terminal::Restarts {
    let mut restarts = terminal::Restarts::default();
    restarts.note(pods);
    restarts
}

#[test]
fn a_crash_loop_with_the_noted_count_waits_for_its_restart() {
    let mut restarts = noted(&[crashing_pod("u1", 5)]);
    let evidence = terminal::pod_evidence(&crashing_pod("u1", 5), Some(&mut restarts));
    assert_eq!(evidence.terminal, None);
    assert_eq!(
        evidence.awaiting_restart,
        [("api-0".to_string(), "main".to_string())]
    );
}

#[test]
fn a_crash_after_the_count_moved_fails_and_says_so() {
    let mut restarts = noted(&[crashing_pod("u1", 5)]);
    terminal::pod_evidence(&crashing_pod("u1", 5), Some(&mut restarts));
    let (reason, message) = terminal::pod_evidence(&crashing_pod("u1", 6), Some(&mut restarts))
        .terminal
        .expect("terminal");
    assert_eq!(reason, TerminalReason::CrashLoop);
    assert_eq!(
        message,
        "pod api-0/main: CrashLoopBackOff after 6 restarts (last=Error exit=1). Kubernetes \
         restarted the container during this deploy, and it crashed again"
    );

    // After a node restarts, its container runtime can lose the old
    // containers, and the kubelet counts restarts from 0 again.
    let mut restarts = noted(&[crashing_pod("u1", 40)]);
    terminal::pod_evidence(&crashing_pod("u1", 40), Some(&mut restarts));
    assert!(
        terminal::pod_evidence(&crashing_pod("u1", 5), Some(&mut restarts))
            .terminal
            .is_some()
    );
}

/// The sentence about a restart appears only for a container the wait saw
/// waiting for its restart.
#[test]
fn only_a_container_the_wait_waited_for_says_it_restarted() {
    let running = |restarts: i64| {
        let mut pod = crashing_pod("u1", restarts);
        pod["status"]["containerStatuses"][0]["state"] = json!({"running": {}});
        pod
    };
    let message = |restarts: &mut terminal::Restarts, count: i64| {
        terminal::pod_evidence(&crashing_pod("u1", count), Some(restarts))
            .terminal
            .expect("terminal")
            .1
    };

    let mut restarts = noted(&[running(0)]);
    assert_eq!(
        message(&mut restarts, 3),
        "pod api-0/main: CrashLoopBackOff after 3 restarts (last=Error exit=1)"
    );

    // Old restarts, then two crashes the wait never saw waiting.
    let mut restarts = noted(&[running(5)]);
    assert_eq!(
        message(&mut restarts, 7),
        "pod api-0/main: CrashLoopBackOff after 7 restarts (last=Error exit=1)"
    );

    // A container that crashes during the wait waits for its restart too.
    let mut restarts = noted(&[running(5)]);
    let waiting = terminal::pod_evidence(&crashing_pod("u1", 5), Some(&mut restarts));
    assert_eq!(waiting.terminal, None);
    assert!(
        message(&mut restarts, 6).ends_with("during this deploy, and it crashed again"),
        "restarted container"
    );
}

#[test]
fn a_pod_the_wait_had_not_seen_counts_at_once() {
    let mut restarts = noted(&[crashing_pod("u1", 5)]);
    assert!(
        terminal::pod_evidence(&crashing_pod("u2", 5), Some(&mut restarts))
            .terminal
            .is_some()
    );
    // Only the first read is noted.
    let mut restarts = noted(&[]);
    restarts.note(&[crashing_pod("u1", 5)]);
    assert!(
        terminal::pod_evidence(&crashing_pod("u1", 5), Some(&mut restarts))
            .terminal
            .is_some()
    );
}

#[test]
fn an_image_pull_or_config_error_counts_at_once() {
    let mut pod = pulling_pod("ImagePullBackOff", "manifest unknown");
    pod["metadata"]["uid"] = json!("u1");
    let mut restarts = noted(std::slice::from_ref(&pod));
    let (reason, _) = terminal::pod_evidence(&pod, Some(&mut restarts))
        .terminal
        .expect("terminal");
    assert_eq!(reason, TerminalReason::ImagePull);

    let mut pod = crashing_pod("u1", 0);
    pod["status"]["containerStatuses"][0] = json!({
        "name": "main",
        "state": {"waiting": {
            "reason": "CreateContainerConfigError",
            "message": "secret \"creds\" not found"
        }},
        "restartCount": 0
    });
    let mut restarts = noted(std::slice::from_ref(&pod));
    let (reason, _) = terminal::pod_evidence(&pod, Some(&mut restarts))
        .terminal
        .expect("terminal");
    assert_eq!(reason, TerminalReason::ContainerConfig);
}

#[test]
fn a_waiting_container_does_not_hide_a_crash_in_the_same_pod() {
    let pod = |second: i64| {
        let mut pod = crashing_pod("u1", 5);
        pod["status"]["containerStatuses"] = json!([
            crashing_container("first", 5),
            crashing_container("second", second)
        ]);
        pod
    };
    let mut restarts = noted(&[pod(3)]);
    let (_, message) = terminal::pod_evidence(&pod(4), Some(&mut restarts))
        .terminal
        .expect("terminal");
    assert!(message.starts_with("pod api-0/second:"), "{message}");
}

#[test]
fn an_init_container_crash_loop_waits_for_its_restart() {
    let pod = |restarts: i64| {
        let mut pod = crashing_pod("u1", 0);
        pod["status"]["containerStatuses"] = json!([]);
        pod["status"]["initContainerStatuses"] =
            json!([crashing_container("wait-for-db", restarts)]);
        pod
    };
    let mut restarts = noted(&[pod(3)]);
    let waiting = terminal::pod_evidence(&pod(3), Some(&mut restarts));
    assert_eq!(waiting.terminal, None);
    assert_eq!(waiting.awaiting_restart[0].1, "wait-for-db");
    let (_, message) = terminal::pod_evidence(&pod(4), Some(&mut restarts))
        .terminal
        .expect("terminal");
    assert!(message.starts_with("pod api-0/wait-for-db:"), "{message}");
}

#[test]
fn without_noted_counts_every_failure_counts() {
    let pod = crashing_pod("u1", 5);
    assert!(classify_pod_terminal(&pod).is_some());
    let evidence = terminal::pods_evidence(&[pod], None);
    assert!(evidence.terminal.is_some());
    assert!(evidence.awaiting_restart.is_empty());
}

fn deadline_passed() -> Value {
    json!({
        "status": {"conditions": [{
            "type": "Progressing",
            "status": "False",
            "reason": "ProgressDeadlineExceeded",
            "message": "ReplicaSet \"api-1\" has timed out progressing.",
            "lastUpdateTime": "2026-01-01T00:05:00Z",
            "lastTransitionTime": "2026-01-01T00:05:00Z"
        }]}
    })
}

mod restart_waits {
    use super::*;
    use crate::cluster::fake_api::FakeApi;

    /// A StatefulSet whose one pod is not ready.
    fn statefulset() -> Value {
        json!({
            "apiVersion": "apps/v1",
            "kind": "StatefulSet",
            "metadata": {"name": "api", "namespace": "default", "generation": 1},
            "spec": {"replicas": 1, "selector": {"matchLabels": {"app": "api"}}},
            "status": {
                "observedGeneration": 1,
                "replicas": 1,
                "readyReplicas": 0,
                "updatedReplicas": 1,
                "currentRevision": "rev-1",
                "updateRevision": "rev-1"
            }
        })
    }

    /// A Job still running, whose one pod has crashed five times.
    fn job_and_pod() -> [Value; 2] {
        let job = json!({
            "apiVersion": "batch/v1",
            "kind": "Job",
            "metadata": {"name": "migrate", "namespace": "default"},
            "spec": {"selector": {"matchLabels": {"job-name": "migrate"}}},
            "status": {"active": 1}
        });
        let mut pod = crashing_pod("u1", 5);
        pod["metadata"]["name"] = json!("migrate-x");
        pod["metadata"]["labels"] = json!({"job-name": "migrate"});
        [job, pod]
    }

    /// A Deployment that is not ready, whose pods the wait reads by its
    /// selector, with `status` merged into its status.
    fn deployment(status: Value) -> Value {
        let mut deployment = json!({
            "apiVersion": "apps/v1",
            "kind": "Deployment",
            "metadata": {"name": "api", "namespace": "default", "generation": 1},
            "spec": {
                "replicas": 1,
                "selector": {"matchLabels": {"app": "api"}},
                "template": {
                    "metadata": {"labels": {"app": "api"}},
                    "spec": {"containers": [{"name": "main", "image": "api:1"}]}
                }
            },
            "status": {"observedGeneration": 1, "replicas": 1, "updatedReplicas": 1}
        });
        if let (Some(target), Some(extra)) = (
            deployment["status"].as_object_mut(),
            status.get("status").and_then(Value::as_object),
        ) {
            target.extend(extra.clone());
        }
        deployment
    }

    type Target = (&'static str, &'static str, &'static str, &'static str);

    fn resource((group, kind, plural, name): Target) -> (ApiResource, ResourceId) {
        let ar = ApiResource {
            group: group.into(),
            version: "v1".into(),
            api_version: format!("{group}/v1"),
            kind: kind.into(),
            plural: plural.into(),
        };
        let rid = ResourceId {
            group: group.into(),
            kind: kind.into(),
            namespace: "default".into(),
            name: name.into(),
        };
        (ar, rid)
    }

    /// The changes of a deploy that changed a ConfigMap the workload
    /// depends on.
    fn upstream_changed() -> Changes {
        Changes {
            applied_at: None,
            changed: vec![ResourceId::new("", "ConfigMap", "default", "api-config")],
        }
    }

    async fn wait(
        api: &FakeApi,
        target: Target,
        changes: Changes,
        timeout: Duration,
    ) -> ReadinessResult {
        let (ar, rid) = resource(target);
        wait_for_ready(
            &api.client(),
            &ar,
            &Scope::Namespaced,
            &rid,
            changes,
            timeout,
            &CancelToken::new(),
            |_| {},
        )
        .await
        .unwrap()
    }

    const STATEFULSET: Target = ("apps", "StatefulSet", "statefulsets", "api");
    const JOB: Target = ("batch", "Job", "jobs", "migrate");
    const DEPLOYMENT: Target = ("apps", "Deployment", "deployments", "api");
    const IDLE: Duration = Duration::from_secs(10);

    /// Change pod `name` after `delay`, as the kubelet does.
    fn later(
        api: &FakeApi,
        delay: u64,
        name: &'static str,
        f: impl FnOnce(&mut Value) + Send + 'static,
    ) {
        let api = api.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(delay)).await;
            api.patch_object("Pod", name, f);
        });
    }

    #[tokio::test(start_paused = true)]
    async fn a_crash_loop_waits_for_its_restart_then_the_idle_budget() {
        let api = FakeApi::new([statefulset(), crashing_pod("u1", 5)]);
        let result = wait(&api, STATEFULSET, upstream_changed(), IDLE).await;
        let ReadinessResult::TimedOut { elapsed, message } = &result else {
            panic!("expected a timeout, got {result:?}");
        };
        assert!(
            (Duration::from_secs(310)..Duration::from_secs(315)).contains(elapsed),
            "{elapsed:?}"
        );
        let waited = elapsed.as_secs();
        assert!(
            message.starts_with(&format!(
                "no readiness progress for {waited}s (timeout 10s, after a 5-minute wait \
                 for the container to restart): "
            )),
            "{message}"
        );
        assert!(
            message.ends_with(&format!(
                "Kubernetes has not restarted container main of pod api-0 in the last \
                 {waited}s. Deleting the pod starts a new one at once: `kubectl delete pod -n \
                 default api-0`."
            )),
            "{message}"
        );
    }

    #[tokio::test(start_paused = true)]
    async fn after_the_restart_the_idle_budget_runs_as_usual() {
        let api = FakeApi::new([statefulset(), crashing_pod("u1", 5)]);
        later(&api, 200, "api-0", |pod| {
            pod["status"]["containerStatuses"][0] = json!({
                "name": "main",
                "state": {"running": {}},
                "restartCount": 6,
                "ready": false
            });
        });
        let result = wait(&api, STATEFULSET, upstream_changed(), IDLE).await;
        let ReadinessResult::TimedOut { elapsed, message } = &result else {
            panic!("expected a timeout, got {result:?}");
        };
        assert!(
            (Duration::from_secs(210)..Duration::from_secs(215)).contains(elapsed),
            "{elapsed:?}"
        );
        assert!(!message.contains("has not restarted"), "{message}");
    }

    #[tokio::test(start_paused = true)]
    async fn a_crash_after_the_restart_fails_the_wait_at_once() {
        let api = FakeApi::new([statefulset(), crashing_pod("u1", 5)]);
        later(&api, 60, "api-0", |pod| {
            pod["status"]["containerStatuses"][0]["restartCount"] = json!(6);
        });
        let started = tokio::time::Instant::now();
        let result = wait(&api, STATEFULSET, upstream_changed(), IDLE).await;
        let ReadinessResult::Failed { message, .. } = &result else {
            panic!("expected a failure, got {result:?}");
        };
        assert_eq!(
            message,
            "CrashLoopBackOff: pod api-0/main: CrashLoopBackOff after 6 restarts \
             (last=Error exit=1). Kubernetes restarted the container during this deploy, and \
             it crashed again"
        );
        let elapsed = started.elapsed();
        assert!(
            (Duration::from_secs(60)..Duration::from_secs(63)).contains(&elapsed),
            "{elapsed:?}"
        );
    }

    #[tokio::test(start_paused = true)]
    async fn a_job_pod_is_not_deleted_to_restart_it() {
        let api = FakeApi::new(job_and_pod());
        let result = wait(&api, JOB, upstream_changed(), IDLE).await;
        let ReadinessResult::TimedOut { elapsed, message } = &result else {
            panic!("expected a timeout, got {result:?}");
        };
        assert!(
            message.ends_with(&format!(
                "Kubernetes has not restarted container main of pod migrate-x in the last {}s.",
                elapsed.as_secs()
            )),
            "{message}"
        );
    }

    #[tokio::test(start_paused = true)]
    async fn without_a_change_upstream_a_crash_loop_fails_at_once() {
        let api = FakeApi::new(job_and_pod());
        let result = wait(&api, JOB, Changes::default(), IDLE).await;
        assert!(
            matches!(&result, ReadinessResult::Failed { message, .. } if message.starts_with("CrashLoopBackOff")),
            "{result:?}"
        );
        let api = FakeApi::new([statefulset(), crashing_pod("u1", 5)]);
        let started = tokio::time::Instant::now();
        let result = wait(&api, STATEFULSET, Changes::default(), IDLE).await;
        assert!(
            matches!(&result, ReadinessResult::Failed { .. }),
            "{result:?}"
        );
        assert_eq!(started.elapsed(), Duration::ZERO);
    }

    fn pulling(uid: &str) -> Value {
        let mut pod = pulling_pod("ImagePullBackOff", "manifest unknown");
        pod["apiVersion"] = json!("v1");
        pod["kind"] = json!("Pod");
        pod["metadata"]["namespace"] = json!("default");
        pod["metadata"]["uid"] = json!(uid);
        pod["metadata"]["labels"] = json!({"app": "api"});
        pod
    }

    /// An image pull error found at the first read fails at once, as it does
    /// without a change upstream.
    #[tokio::test(start_paused = true)]
    async fn an_image_pull_error_fails_at_once() {
        let api = FakeApi::new([deployment(json!({})), pulling("p1")]);
        let started = tokio::time::Instant::now();
        let result = wait(&api, DEPLOYMENT, upstream_changed(), IDLE).await;
        assert!(
            matches!(&result, ReadinessResult::Failed { message, .. } if message.starts_with("ImagePullBackOff")),
            "{result:?}"
        );
        assert_eq!(started.elapsed(), Duration::ZERO);
    }

    /// A pod whose container runs but is not ready.
    fn running_pod() -> Value {
        let mut pod = crashing_pod("u1", 5);
        pod["status"]["containerStatuses"][0] = json!({
            "name": "main",
            "state": {"running": {}},
            "restartCount": 5,
            "ready": false
        });
        pod
    }

    /// A progress deadline that had passed when the wait first read the
    /// Deployment does not count, whatever state its pods are in.
    #[tokio::test(start_paused = true)]
    async fn a_progress_deadline_from_before_the_wait_does_not_count() {
        let api = FakeApi::new([deployment(deadline_passed()), crashing_pod("u1", 5)]);
        let result = wait(&api, DEPLOYMENT, upstream_changed(), IDLE).await;
        let ReadinessResult::TimedOut { elapsed, .. } = &result else {
            panic!("expected a timeout, got {result:?}");
        };
        assert!(*elapsed >= Duration::from_secs(310), "{elapsed:?}");

        // The crash loop restarts and its container runs but is not ready.
        let api = FakeApi::new([deployment(deadline_passed()), crashing_pod("u1", 5)]);
        later(&api, 30, "api-0", |pod| {
            pod["status"]["containerStatuses"][0] = json!({
                "name": "main",
                "state": {"running": {}},
                "restartCount": 6,
                "ready": false
            });
        });
        let result = wait(&api, DEPLOYMENT, upstream_changed(), IDLE).await;
        assert!(
            matches!(&result, ReadinessResult::TimedOut { .. }),
            "{result:?}"
        );

        // A running container, and a Deployment with no pods.
        for objects in [
            vec![deployment(deadline_passed()), running_pod()],
            vec![deployment(deadline_passed())],
        ] {
            let api = FakeApi::new(objects);
            let result = wait(&api, DEPLOYMENT, upstream_changed(), IDLE).await;
            let ReadinessResult::TimedOut { elapsed, .. } = &result else {
                panic!("expected a timeout, got {result:?}");
            };
            assert!(*elapsed >= IDLE, "{elapsed:?}");
        }

        let api = FakeApi::new([deployment(deadline_passed()), crashing_pod("u1", 5)]);
        let result = wait(&api, DEPLOYMENT, Changes::default(), IDLE).await;
        assert!(
            matches!(&result, ReadinessResult::Failed { message, .. } if message.starts_with("ProgressDeadlineExceeded")),
            "{result:?}"
        );
    }

    /// A progress deadline that passes during the wait fails it, also when
    /// the Deployment passed one before the wait.
    #[tokio::test(start_paused = true)]
    async fn a_progress_deadline_that_passes_during_the_wait_counts() {
        let pass_deadline = |deployment: &mut Value| {
            let mut condition = deadline_passed()["status"]["conditions"][0].clone();
            condition["lastTransitionTime"] = json!("2026-01-01T01:00:00Z");
            deployment["status"]["conditions"] = json!([condition]);
        };
        for status in [json!({}), deadline_passed()] {
            let api = FakeApi::new([deployment(status), running_pod()]);
            let patched = api.clone();
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_secs(5)).await;
                patched.patch_object("Deployment", "api", pass_deadline);
            });
            let started = tokio::time::Instant::now();
            let result = wait(&api, DEPLOYMENT, upstream_changed(), IDLE).await;
            assert!(
                matches!(&result, ReadinessResult::Failed { message, .. } if message.starts_with("ProgressDeadlineExceeded")),
                "{result:?}"
            );
            assert!(started.elapsed() < IDLE, "{:?}", started.elapsed());
        }
    }

    #[tokio::test(start_paused = true)]
    async fn a_timeout_names_three_containers_and_counts_the_rest() {
        let pods = ["api-0", "api-1", "api-2", "api-3", "api-4"].map(|name| {
            let mut pod = crashing_pod(name, 5);
            pod["metadata"]["name"] = json!(name);
            pod
        });
        let mut objects = vec![statefulset()];
        objects.extend(pods);
        let api = FakeApi::new(objects);
        let result = wait(&api, STATEFULSET, upstream_changed(), IDLE).await;
        let ReadinessResult::TimedOut { elapsed, message } = &result else {
            panic!("expected a timeout, got {result:?}");
        };
        assert!(
            message.ends_with(&format!(
                "Kubernetes has not restarted container main of pod api-0, container main of \
                 pod api-1, container main of pod api-2, or 2 other containers in the last {}s. \
                 Deleting the pods starts new ones at once, for example: `kubectl delete pod -n \
                 default api-0 api-1 api-2`.",
                elapsed.as_secs()
            )),
            "{message}"
        );
    }
}

/// A rule for a policy with one status entry for each Gateway or listener.
const POLICY_RULE: &str = r#"{"everyCondition":{"path":"/status/ancestors","status":"True","type":"Accepted"},"failed":[{"anyCondition":{"path":"/status/ancestors","status":"False","type":"Accepted"}}]}"#;

/// Build a policy at generation 2 whose `status.ancestors` has one entry for
/// each list of conditions.
fn policy(entries: &[Value]) -> DynamicObject {
    let ancestors: Vec<Value> = entries
        .iter()
        .map(|conditions| json!({"ancestorRef": {"name": "web"}, "conditions": conditions}))
        .collect();
    with_generation(
        make_annotated_obj(POLICY_RULE, json!({"status": {"ancestors": ancestors}})),
        2,
    )
}

fn accepted(status: &str, generation: i64) -> Value {
    json!({"type": "Accepted", "status": status, "observedGeneration": generation})
}

#[test]
fn every_condition_parses_with_its_failed_form() {
    let parsed = declared_readiness(&make_annotated_obj(POLICY_RULE, json!({}))).expect("parses");
    assert!(matches!(
        parsed.ready,
        ReadyRule::EveryCondition { list, condition_type, status }
            if list == "/status/ancestors" && condition_type == "Accepted" && status == "True"
    ));
    assert_eq!(
        parsed.failed,
        vec![FailedRule::AnyCondition {
            list: "/status/ancestors".into(),
            condition_type: "Accepted".into(),
            status: "False".into(),
            reason: None,
            hint: None,
        }]
    );
    for bad in [
        r#"{"everyCondition":{"type":"Accepted","status":"True"}}"#,
        r#"{"everyCondition":{"path":"status.ancestors","type":"Accepted","status":"True"}}"#,
        r#"{"everyCondition":{"path":"/status/ancestors","type":"Accepted"}}"#,
        r#"{"everyCondition":{"path":"/status/ancestors","status":"True"}}"#,
    ] {
        let obj = make_annotated_obj(bad, json!({}));
        assert!(declared_readiness(&obj).is_none(), "should reject: {bad}");
    }
}

// Every entry must have the condition for the current spec, wherever it stands
// among the entry's conditions. A policy with no entry waits.
#[test]
fn every_condition_waits_for_all_entries() {
    let overridden = json!({"type": "Overridden", "status": "True", "observedGeneration": 2});
    let first = json!([overridden, accepted("True", 2)]);
    let second = json!([accepted("True", 2)]);
    let kind = gk("ClientTrafficPolicy");
    assert!(check_readiness(&policy(&[first.clone(), second]), kind));

    let reason = |obj: &DynamicObject| {
        assert!(!check_readiness(obj, kind));
        not_ready_reason(obj, kind)
    };
    let rule =
        "declared readiness condition Accepted=True in every entry of status.ancestors, currently";
    let no_status = with_generation(make_annotated_obj(POLICY_RULE, json!({})), 2);
    for empty in [no_status, policy(&[])] {
        assert_eq!(
            reason(&empty),
            format!("{rule} status.ancestors has no entries yet")
        );
    }
    assert_eq!(
        reason(&policy(&[first.clone(), json!([overridden])])),
        format!("{rule} entry 2 of 2 has no Accepted condition yet")
    );
    assert_eq!(
        reason(&policy(&[first.clone(), json!([accepted("True", 1)])])),
        format!("{rule} entry 2 of 2 has Accepted=True, observed generation 1 of 2")
    );
    assert_eq!(
        reason(&policy(&[first, json!([accepted("Unknown", 2)])])),
        format!("{rule} entry 2 of 2 has Accepted=Unknown")
    );
}

// One refused entry ends the wait at once with the controller's own reason and
// message, although another entry is accepted. A verdict on an older spec does
// not.
#[test]
fn any_condition_fails_on_one_refused_entry() {
    let refused = |generation: i64| {
        json!([
            {"type": "Overridden", "status": "True", "observedGeneration": generation},
            {
                "type": "Accepted",
                "status": "False",
                "reason": "Conflicted",
                "message": "Unable to target Gateway web, another ClientTrafficPolicy has already attached to it",
                "observedGeneration": generation,
            },
        ])
    };
    let kind = gk("ClientTrafficPolicy");
    let failure = declared_failure(
        &policy(&[json!([accepted("True", 2)]), refused(2)]),
        kind,
        None,
    )
    .expect("matches");
    assert!(failure.confirmed);
    assert_eq!(
        failure.message,
        "its controller rejected it with Accepted=False (Conflicted): Unable to target Gateway web, another ClientTrafficPolicy has already attached to it. This will not fix itself, so Kix stopped waiting. Change this ClientTrafficPolicy in the package or cluster definition that creates it, then deploy again."
    );

    let stale = policy(&[json!([accepted("True", 2)]), refused(1)]);
    assert!(declared_failure(&stale, kind, None).is_none());
    assert!(!check_readiness(&stale, kind));

    // An old verdict in one entry does not hide a current one in another.
    assert!(declared_failure(&policy(&[refused(1), refused(2)]), kind, None).is_some());
    assert!(declared_failure(&policy(&[]), kind, None).is_none());
}

/// A package's hint replaces the generic next step of a rejection.
#[test]
fn a_hint_replaces_the_next_step_of_a_rejection() {
    let any = r#"{"everyCondition":{"path":"/status/ancestors","status":"True","type":"Accepted"},"failed":[{"anyCondition":{"path":"/status/ancestors","status":"False","type":"Accepted"},"hint":"Do this."}]}"#;
    let path = r#"{"path":"/status/phase","equals":"Ready","failed":[{"path":"/status/phase","equals":"Bad","rejected":true,"hint":"Do this."}]}"#;
    let condition = json!({"type": "Accepted", "status": "False", "reason": "Taken"});
    for (rule, status, reported) in [
        (
            any,
            json!({"ancestors": [{"conditions": [condition]}]}),
            "Accepted=False (Taken)",
        ),
        (path, json!({"phase": "Bad"}), "status.phase=Bad"),
    ] {
        let obj = make_annotated_obj(rule, json!({ "status": status }));
        assert_eq!(
            declared_failure(&obj, gk("Widget"), None)
                .expect("matches")
                .message,
            format!(
                "its controller rejected it with {reported}. This will not fix itself, so Kix stopped waiting. Do this."
            )
        );
    }
}

#[test]
fn any_condition_compares_a_declared_reason() {
    let rule = r#"{"everyCondition":{"path":"/status/ancestors","status":"True","type":"Accepted"},"failed":[{"anyCondition":{"path":"/status/ancestors","reason":"Conflicted","status":"False","type":"Accepted"}}]}"#;
    let refused = |reason: &str| {
        make_annotated_obj(
            rule,
            json!({"status": {"ancestors": [{"conditions": [
                {"type": "Accepted", "status": "False", "reason": reason}
            ]}]}}),
        )
    };
    let kind = gk("ClientTrafficPolicy");
    assert!(declared_failure(&refused("Conflicted"), kind, None).is_some());
    assert!(declared_failure(&refused("TargetNotFound"), kind, None).is_none());
}
