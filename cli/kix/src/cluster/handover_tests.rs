use super::*;

const WEB: &str = r#"k:{"name":"web"}"#;
const OLD: &str = r#"k:{"name":"old"}"#;
const TCP: &str = r#"k:{"containerPort":53,"protocol":"TCP"}"#;
const UDP: &str = r#"k:{"containerPort":53,"protocol":"UDP"}"#;

fn entry(manager: &str, operation: &str, version: &str, fields: Value) -> Value {
    json!({
        "manager": manager,
        "operation": operation,
        "apiVersion": version,
        "fieldsType": "FieldsV1",
        "fieldsV1": fields,
    })
}

/// Return a Deployment as Helm installed it, with an environment variable a
/// person added and a replica count an autoscaler set.
fn installed() -> DynamicObject {
    let ports = json!({
        ".": {},
        (TCP): { ".": {}, "f:containerPort": {}, "f:protocol": {} },
        (UDP): { ".": {}, "f:containerPort": {}, "f:protocol": {}, "f:name": {} },
    });
    let web = json!({
        ".": {}, "f:name": {}, "f:image": {}, "f:args": {}, "f:ports": ports,
        "f:livenessProbe": { ".": {}, "f:httpGet": { ".": {}, "f:port": {} } },
    });
    serde_json::from_value(json!({
        "apiVersion": "apps/v1",
        "kind": "Deployment",
        "metadata": {
            "name": "web", "namespace": "app", "resourceVersion": "7",
            "labels": { "app": "web", "helm.sh/chart": "web-1" },
            "managedFields": [
                entry("helm", "Update", "apps/v1", json!({
                    "f:metadata": { "f:labels": { ".": {}, "f:app": {}, "f:helm.sh/chart": {} } },
                    "f:spec": {
                        "f:selector": {},
                        "f:template": { "f:spec": {
                            "f:hostNetwork": {},
                            "f:containers": { (WEB): web, (OLD): { ".": {}, "f:name": {}, "f:image": {} } },
                        } },
                    },
                })),
                entry("kubectl-edit", "Update", "apps/v1", json!({
                    "f:spec": { "f:template": { "f:spec": { "f:containers": { (WEB): {
                        "f:env": { ".": {}, "k:{\"name\":\"DEBUG\"}": { ".": {}, "f:name": {}, "f:value": {} } },
                    } } } } },
                })),
                entry("autoscaler", "Update", "apps/v1", json!({ "f:spec": { "f:replicas": {} } })),
            ],
        },
        "spec": {
            "replicas": 4,
            "selector": { "matchLabels": { "app": "web" } },
            "template": { "spec": {
                "hostNetwork": true,
                "containers": [
                    {
                        "name": "web", "image": "web:1", "args": ["--a", "--b"],
                        "env": [{ "name": "DEBUG", "value": "1" }],
                        "ports": [
                            { "containerPort": 53, "protocol": "TCP" },
                            { "containerPort": 53, "protocol": "UDP", "name": "dns" },
                        ],
                        "livenessProbe": { "httpGet": { "port": 80 } },
                    },
                    { "name": "old", "image": "old:1" },
                ],
            } },
        },
    }))
    .unwrap()
}

fn build() -> Value {
    json!({
        "apiVersion": "apps/v1",
        "kind": "Deployment",
        "metadata": { "name": "web", "namespace": "app", "labels": { "app": "web" } },
        "spec": {
            "selector": { "matchLabels": { "app": "web" } },
            "template": { "spec": { "containers": [
                { "name": "new", "image": "new:1" },
                {
                    "name": "web", "image": "web:2", "args": ["--a"],
                    "env": [{ "name": "MODE", "value": "x" }],
                    "ports": [{ "containerPort": 53 }],
                    "livenessProbe": { "tcpSocket": { "port": 80 } },
                },
            ] } },
        },
    })
}

fn paths(fields: &[RemovedField]) -> Vec<&str> {
    fields.iter().map(|f| f.path.as_str()).collect()
}

fn managers(moves: &Moves) -> Vec<(&str, &str)> {
    fn name(field: &Option<String>) -> &str {
        field.as_deref().unwrap_or_default()
    }
    moves
        .entries
        .iter()
        .map(|e| (name(&e.manager), name(&e.operation)))
        .collect()
}

/// A container, a port, a probe, a label, and a field that only Helm set go.
/// A list Kubernetes treats as one value is the build's. An environment
/// variable a person added and a replica count an autoscaler set stay.
#[test]
fn what_only_the_installer_set_goes() {
    let live = installed();
    let manager = FieldManager::of("prod");
    let moves = moves(&live, &build(), &manager).unwrap();
    assert_eq!(
        managers(&moves),
        [
            ("kix/prod", "Apply"),
            ("kubectl-edit", "Update"),
            ("autoscaler", "Update"),
        ]
    );
    let before = serde_json::to_value(&live).unwrap();
    let after = target(&before, &build(), &moves);
    let pod = &after["spec"]["template"]["spec"];
    assert_eq!(pod.get("hostNetwork"), None);
    assert_eq!(after["spec"]["replicas"], 4);
    assert_eq!(after["metadata"]["labels"], json!({ "app": "web" }));
    assert_eq!(
        pod["containers"],
        json!([
            { "name": "new", "image": "new:1" },
            {
                "name": "web", "image": "web:2", "args": ["--a"],
                "env": [{ "name": "MODE", "value": "x" }, { "name": "DEBUG", "value": "1" }],
                "ports": [{ "containerPort": 53 }],
                "livenessProbe": { "tcpSocket": { "port": 80 } },
            },
        ])
    );
    assert_eq!(
        paths(&removed(&before, &after, &after)),
        [
            "$.metadata.labels.helm.sh/chart",
            "$.spec.template.spec.containers[old]",
            "$.spec.template.spec.containers[web].args[1]",
            "$.spec.template.spec.containers[web].livenessProbe.httpGet",
            // The API server gives the port its protocol again.
            "$.spec.template.spec.containers[web].ports[53:TCP].protocol",
            "$.spec.template.spec.containers[web].ports[53:UDP]",
            "$.spec.template.spec.hostNetwork",
        ]
    );
    assert!(
        removed(&before, &after, &after)
            .iter()
            .all(|f| f.managers == ["helm"])
    );
}

/// A kind without a status subresource keeps the status in the installer's
/// main entry. A plan shows no status, so it stays with the installer.
#[test]
fn a_status_stays_with_the_installer() {
    let status = json!({ "f:status": { "f:phase": {} } });
    let widget = |fields: Value| -> DynamicObject {
        serde_json::from_value(json!({
            "apiVersion": "example.com/v1", "kind": "Widget",
            "metadata": { "name": "w", "managedFields": [
                entry("helm", "Update", "example.com/v1", fields),
            ] },
            "spec": { "size": 1, "old": true },
            "status": { "phase": "Ready" },
        }))
        .unwrap()
    };
    let build = json!({
        "apiVersion": "example.com/v1", "kind": "Widget",
        "metadata": { "name": "w" }, "spec": { "size": 1 },
    });
    let manager = FieldManager::of("prod");
    let live = widget(json!({
        "f:spec": { "f:size": {}, "f:old": {} }, "f:status": { "f:phase": {} },
    }));
    let moved = moves(&live, &build, &manager).unwrap();
    assert_eq!(
        managers(&moved),
        [("kix/prod", "Apply"), ("helm", "Update")]
    );
    assert_eq!(moved.others, status);
    let before = serde_json::to_value(&live).unwrap();
    let after = target(&before, &build, &moved);
    assert_eq!(after["status"], json!({ "phase": "Ready" }));
    assert_eq!(paths(&removed(&before, &after, &after)), ["$.spec.old"]);

    assert_eq!(moves(&widget(status), &build, &manager), None);
}

/// A field the build leaves out can have a default in Kubernetes. It is
/// listed when the default is another value than the installer's, as for a
/// replica count that no autoscaler holds. A label whose key starts like a
/// removed one is the build's.
#[test]
fn a_field_that_gets_its_default_again_is_listed() {
    let live = json!({
        "metadata": { "managedFields": [
            entry("helm", "Update", "apps/v1", json!({ "f:spec": {
                "f:replicas": {}, "f:paused": {}, "f:revisionHistoryLimit": {},
            }, "f:metadata": { "f:labels": { "f:app": {}, "f:app.io/by": {} } } })),
        ], "labels": { "app": "web", "app.io/by": "Helm" } },
        "spec": { "replicas": 5, "paused": true, "revisionHistoryLimit": 10, "minReadySeconds": 3 },
    });
    let metadata = json!({ "labels": { "app.io/by": "kix" } });
    let target = json!({ "metadata": metadata, "spec": { "minReadySeconds": 4 } });
    let result = json!({
        "metadata": metadata,
        "spec": { "replicas": 1, "revisionHistoryLimit": 10, "minReadySeconds": 4 }
    });
    let field = |path: &str, defaulted| RemovedField {
        path: path.into(),
        managers: vec!["helm".into()],
        defaulted,
        loses_data: false,
    };
    assert_eq!(
        removed(&live, &target, &result),
        [
            field("$.metadata.labels.app", false),
            field("$.spec.paused", false),
            field("$.spec.replicas", true),
        ]
    );
}

/// The keys of a Secret or ConfigMap are data that a takeover deletes. A
/// label, a `data` field of another kind, and a path that starts like one
/// are not.
#[test]
fn a_key_of_a_secret_or_config_map_is_data() {
    let lost = |api: &str, kind: &str| -> Vec<String> {
        let live = json!({
            "apiVersion": api, "kind": kind,
            "metadata": { "labels": { "data": "x" }, "managedFields": [
                entry("helm", "Update", api, json!({
                    "f:metadata": { "f:labels": { "f:data": {} } },
                    "f:data": { "f:tls.key": {} }, "f:binaryData": { "f:b": {} }, "f:dataOld": {},
                })),
            ] },
            "data": { "tls.key": "a", "kept": "b" }, "binaryData": { "b": "c" }, "dataOld": "d",
        });
        let build = json!({
            "apiVersion": api, "kind": kind, "metadata": {}, "data": { "kept": "b" },
        });
        let fields = removed(&live, &build, &build);
        assert_eq!(fields.len(), 4, "{fields:?}");
        let data = fields.into_iter().filter(|f| f.loses_data);
        data.map(|f| f.path).collect()
    };
    for kind in ["Secret", "ConfigMap"] {
        let paths = lost("v1", kind);
        assert_eq!(paths.len(), 2, "{paths:?}");
        assert!(paths[0].starts_with("$.binaryData") && paths[1].starts_with("$.data"));
    }
    assert!(lost("example.com/v1", "Secret").is_empty());
    assert!(lost("v1", "Service").is_empty());
}

/// A field the build cedes stays with the installer, and so does its value.
#[test]
fn a_ceded_field_stays_with_the_installer() {
    let mut manifest = build();
    manifest["metadata"]["annotations"] =
        json!({ (crate::manifest::keys::CEDE_FIELDS): "spec.template.spec.hostNetwork" });
    let live = installed();
    let moves = moves(&live, &manifest, &FieldManager::of("prod")).unwrap();
    assert_eq!(managers(&moves)[1], ("helm", "Update"));
    assert_eq!(
        moves.entries[1].fields_v1.as_ref().unwrap().0,
        json!({ "f:spec": { "f:template": { "f:spec": { "f:hostNetwork": {} } } } })
    );
    let after = target(&serde_json::to_value(&live).unwrap(), &manifest, &moves);
    assert_eq!(after["spec"]["template"]["spec"]["hostNetwork"], true);
}

/// Nothing moves from an object no installer wrote, nor from an entry
/// written through another API version. Two installers' entries and Kix's
/// own become one.
#[test]
fn entries_move_only_from_installers_of_the_same_version() {
    let manager = FieldManager::of("prod");
    let object = |entries: Value| -> DynamicObject {
        let mut live = installed();
        live.metadata.managed_fields = serde_json::from_value(entries).unwrap();
        live
    };
    let label = |name: &str| json!({ "f:metadata": { "f:labels": { (name): {} } } });
    let moved = |entries| moves(&object(entries), &build(), &manager);

    assert_eq!(
        moved(json!([entry(
            "kubectl-create",
            "Update",
            "apps/v1",
            label("f:a")
        )])),
        None
    );
    assert_eq!(
        moved(json!([entry(
            "helm",
            "Update",
            "apps/v1beta1",
            label("f:a")
        )])),
        None
    );
    // `kubectl` is an installer only as `kubectl apply --server-side`.
    let kubectl = |operation| {
        moved(json!([entry(
            "kubectl",
            operation,
            "apps/v1",
            label("f:a")
        )]))
    };
    assert_eq!(kubectl("Update"), None);
    assert!(kubectl("Apply").is_some());
    // Only an earlier run that stopped leaves such an entry on an object
    // without Kix's label.
    let own = json!([entry("kix/prod", "Apply", "apps/v1", label("f:a"))]);
    let stopped = object(own);
    assert!(interrupted(&stopped, &manager));
    assert!(moves(&stopped, &build(), &manager).is_some());
    let mut deployed = stopped;
    let labels = deployed.metadata.labels.get_or_insert_default();
    labels.insert("app.kubernetes.io/managed-by".into(), "kix".into());
    assert!(!interrupted(&deployed, &manager));
    assert_eq!(moves(&deployed, &build(), &manager), None);
    let mut status = entry("helm", "Update", "apps/v1", label("f:a"));
    status["subresource"] = json!("status");
    assert_eq!(moved(json!([status])), None);

    let all = moved(json!([
        entry(
            "kubectl-client-side-apply",
            "Update",
            "apps/v1",
            label("f:a")
        ),
        entry("kix/prod", "Apply", "apps/v1", label("f:b")),
        entry("helm", "Apply", "apps/v1", label("f:c")),
    ]))
    .unwrap();
    assert_eq!(managers(&all), [("kix/prod", "Apply")]);
    assert_eq!(
        all.own,
        json!({ "f:metadata": { "f:labels": { "f:a": {}, "f:b": {}, "f:c": {} } } })
    );
}
