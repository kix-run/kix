use super::*;
use crate::cli::StatusCheck;
use document::{Kubernetes, Problem, build, selected};
use kix::cluster::drift::{DriftVerdict, ForeignOwner};
use kix::cluster::observe::{
    ClusterView, Deleting, ExpectedFrom, FailedDeploy, Leaving, ObjectView, Presence, Readiness,
    StoppedDeploy,
};
use kix::manifest::types::ResourceId;

fn pinned(sha256: &str) -> PinnedInterface {
    PinnedInterface {
        consumer: "acme".into(),
        path: Some("kix-interface/prod.json".into()),
        sha256: sha256.into(),
    }
}

fn publishing(sha256: &str) -> Record {
    Record {
        has_build_spec: true,
        published_interfaces: [("acme".to_string(), sha256.to_string())].into(),
        ..Record::default()
    }
}

fn note(live: Result<Option<Record>, RecordsError>) -> Option<String> {
    interface_note("acme-prod", "prod", &pinned("aa"), live).unwrap()
}

fn refused(code: u16) -> RecordsError {
    RecordsError {
        op: "list",
        name: None,
        source: kube::Error::Api(
            kube::core::Status::failure("refused", "Forbidden")
                .with_code(code)
                .boxed(),
        ),
    }
}

fn live(git_version: &str) -> Result<LiveVersion, kubernetes_version::ReadError> {
    Ok(LiveVersion {
        git_version: git_version.to_string(),
        version: kubernetes_version::Version::parse(git_version).unwrap(),
    })
}

/// A value Kix could not read gives a note that says why, and the
/// document carries `null` for it.
#[test]
fn an_unread_kubernetes_id_or_version_gives_a_note() {
    let id = KubernetesId::of(
        Ok("4d7b1c2e-9f3a-4b8e-a1c5-6d2e8f0a9b3c".into()),
        live("v1.31.4+k3s1"),
    );
    assert_eq!(
        id.uid.as_deref(),
        Some("4d7b1c2e-9f3a-4b8e-a1c5-6d2e8f0a9b3c")
    );
    assert_eq!(id.version.as_deref(), Some("v1.31.4+k3s1"));
    assert!(id.unread_notes().is_empty());

    let id = KubernetesId::of(
        Err(refused(403).source),
        Err(kubernetes_version::ReadError::Api(refused(503).source)),
    );
    assert_eq!((id.uid.as_deref(), id.version.as_deref()), (None, None));
    let notes = id.unread_notes();
    assert!(notes[0].contains("get on namespaces"), "{notes:?}");
    assert!(notes[1].contains("not read: HTTP 503"), "{notes:?}");
}

#[test]
fn the_same_interface_says_nothing() {
    assert_eq!(note(Ok(Some(publishing("aa")))), None);
}

#[test]
fn a_new_interface_says_to_commit_it() {
    assert_eq!(
        note(Ok(Some(publishing("bb")))).as_deref(),
        Some(
            "warning: 'acme-prod' was built with a different interface file than platform \
             'prod' is running now.\n  Next: copy 'prod's current interface file to \
             `kix-interface/prod.json`, commit it, and run `kix deploy acme-prod`."
        )
    );
}

#[test]
fn a_withdrawn_interface_says_so() {
    assert_eq!(
        note(Ok(Some(Record {
            has_build_spec: true,
            ..Record::default()
        })))
        .as_deref(),
        Some(
            "warning: platform 'prod' no longer publishes an interface for consumer 'acme', \
             which 'acme-prod' was built with.\n  Next: ask the 'prod' platform team to \
             restore `consumers.acme`, or update 'acme-prod's `kix.interface` file and \
             redeploy 'acme-prod'."
        )
    );
}

/// A record an older Kix wrote for the operator says nothing about the
/// platform's consumers.
#[test]
fn a_record_without_its_builds_spec_is_not_compared() {
    let text = note(Ok(Some(Record::default()))).unwrap();
    assert!(text.starts_with("note: cannot verify"), "{text}");
}

#[test]
fn no_live_platform_says_so() {
    assert_eq!(
        note(Ok(None)).as_deref(),
        Some(
            "note: cannot verify whether 'acme-prod' matches platform 'prod': 'prod' has no \
             active deploy on this Kubernetes cluster."
        )
    );
}

#[test]
fn a_forbidden_read_says_so_and_another_failure_is_raised() {
    assert_eq!(
        note(Err(refused(403))).as_deref(),
        Some(
            "note: cannot verify whether 'acme-prod' matches platform 'prod': this \
             Kubernetes account is not allowed to read 'prod's deploy record (HTTP 403)."
        )
    );
    assert!(interface_note("acme-prod", "prod", &pinned("aa"), Err(refused(500))).is_err());
}

fn h(c: char) -> String {
    c.to_string().repeat(32)
}

fn object(
    c: char,
    kind: &str,
    ns: &str,
    name: &str,
    package: Option<&str>,
    presence: Presence,
) -> ObjectView {
    let present = matches!(presence, Presence::Present | Presence::External);
    ObjectView {
        needs: vec![],
        uid: present.then(|| format!("uid-{name}")),
        resource_version: present.then(|| "1".to_string()),
        applied_hash: None,
        records: vec!["shop-7f3a2b1c0d9e".into()],
        lifecycle: None,
        unread: (presence == Presence::Unknown)
            .then(|| format!("this account may not list {kind} objects")),
        hash: h(c),
        rid: ResourceId {
            group: String::new(),
            kind: kind.into(),
            namespace: ns.into(),
            name: name.into(),
        },
        named: true,
        package: package.map(str::to_string),
        presence,
        content: present.then_some(DriftVerdict::InSync),
        readiness: Readiness::NotApplicable,
        deleting: None,
        depends_on: vec![],
    }
}

/// A cluster `shop` with one package of each kind of problem, one healthy
/// package, an object of a kind the account may not list, and a
/// cluster-level Namespace.
fn shop() -> Observation {
    let mut pg_config = object(
        'c',
        "ConfigMap",
        "db",
        "pg-config",
        Some("db/postgres"),
        Presence::Present,
    );
    pg_config.content = Some(DriftVerdict::Drifted {
        foreign: vec![ForeignOwner {
            manager: "kubectl-edit".into(),
            operation: "Update".into(),
            subresource: None,
            time: Some("2026-11-12T09:00:00+00:00".into()),
            paths: vec!["data.max_connections".into()],
            unshared_paths: vec!["data.max_connections".into()],
        }],
        unrecorded_scale: None,
    });
    let mut vault = object(
        'v',
        "Deployment",
        "vault",
        "vaultwarden",
        Some("vault/vaultwarden"),
        Presence::Present,
    );
    vault.readiness = Readiness::NotReady("0/1 ready, 0/1 updated".into());
    vault.depends_on = vec![h('s')];
    let mut stamped_later = object(
        'u',
        "ConfigMap",
        "vault",
        "vaultwarden-env",
        Some("vault/vaultwarden"),
        Presence::Present,
    );
    stamped_later.content = Some(DriftVerdict::Unstamped);
    let objects = vec![
        object(
            'i',
            "Deployment",
            "ingress",
            "ingress-nginx",
            Some("ingress/ingress-nginx"),
            Presence::Present,
        ),
        pg_config,
        object(
            'p',
            "StatefulSet",
            "db",
            "postgres",
            Some("db/postgres"),
            Presence::Present,
        ),
        vault,
        stamped_later,
        object(
            's',
            "Secret",
            "vault",
            "vaultwarden-db",
            Some("vault/vaultwarden"),
            Presence::Missing,
        ),
        object(
            'k',
            "Secret",
            "vault",
            "vaultwarden-admin",
            Some("vault/vaultwarden"),
            Presence::Unknown,
        ),
        object(
            'n',
            "Namespace",
            "_cluster",
            "vault",
            None,
            Presence::Present,
        ),
    ];
    Observation {
        clusters: vec![ClusterView {
            cluster: "shop".into(),
            record: Record {
                name: "shop-7f3a2b1c0d9e".into(),
                phase: "Active".into(),
                identity_hash: Some(h('r')),
                deployed_at: Some("2026-11-11T10:00:00Z".into()),
                ..Record::default()
            },
            expected_from: ExpectedFrom::Index,
            objects,
            leaving: vec![],
            failed: None,
            stopped: vec![],
            kept: vec![],
        }],
        unreadable: vec!["secrets".into()],
        unavailable: Vec::new(),
        problems: vec![],
        copies: vec![],
    }
}

fn kubernetes() -> Kubernetes {
    Kubernetes {
        context: Some("prod".into()),
        server: Some("https://prod.example:6443".into()),
        uid: Some("4d7b1c2e".into()),
        version: Some("v1.33.1".into()),
        from_objects: vec![],
    }
}

fn document(checks: &[StatusCheck], package: Option<&str>) -> StatusDocument {
    build(
        &shop(),
        kubernetes(),
        &BTreeMap::new(),
        &selected(checks),
        package,
    )
    .unwrap()
}

fn two_days_ago(_: &str) -> String {
    "2d0h ago".into()
}

/// Every check runs by default. A missing object, a changed one, and one
/// that is not ready each count, and the command exits 2.
#[test]
fn every_check_runs_and_a_problem_exits_2() {
    let doc = document(&[], None);
    assert_eq!(
        doc.checks,
        [
            StatusCheck::Presence,
            StatusCheck::Drift,
            StatusCheck::Readiness
        ]
    );
    let s = doc.summary;
    assert_eq!(
        (s.resources, s.ok, s.missing, s.changed, s.not_ready),
        (8, 3, 1, 1, 1)
    );
    assert_eq!(s.not_checked, 2);
    assert_eq!(doc.exit(), Exit::StatusFoundProblem);

    let vault = &doc.clusters[0].packages[2];
    assert_eq!(vault.name.as_deref(), Some("vault/vaultwarden"));
    let secret = vault
        .resources
        .iter()
        .find(|r| r.name == "vaultwarden-db")
        .unwrap();
    assert_eq!(secret.problems, [Problem::Missing]);
    assert_eq!(secret.needed_by, ["Deployment vault/vaultwarden"]);
    let admin = vault
        .resources
        .iter()
        .find(|r| r.name == "vaultwarden-admin")
        .unwrap();
    assert!(admin.problems.is_empty() && admin.not_checked);
    assert_eq!(doc.clusters[0].packages.last().unwrap().name, None);
}

/// Only the selected checks count. A missing object counts under every
/// check, because none can run on it.
#[test]
fn only_the_selected_checks_count() {
    let doc = document(&[StatusCheck::Drift], None);
    let s = doc.summary;
    assert_eq!((s.missing, s.changed, s.not_ready), (1, 1, 0));
    let vault = &doc.clusters[0].packages[2].resources;
    assert!(vault.iter().all(|r| r.ready.is_none()));

    let doc = document(&[StatusCheck::Readiness, StatusCheck::Readiness], None);
    assert_eq!(doc.checks, [StatusCheck::Readiness]);
    let s = doc.summary;
    assert_eq!((s.missing, s.changed, s.not_ready), (1, 0, 1));
    assert!(
        doc.clusters[0]
            .packages
            .iter()
            .flat_map(|p| &p.resources)
            .all(|r| r.drift.is_none())
    );
}

/// Objects of a kind the account may not list are not checked, and pass.
#[test]
fn objects_the_account_cannot_see_pass_as_not_checked() {
    let doc = document(&[], Some("ingress-nginx"));
    assert_eq!(doc.exit(), Exit::Success);
    let mut seen = shop();
    seen.clusters[0]
        .objects
        .retain(|o| o.presence != Presence::Missing && o.package.as_deref() != Some("db/postgres"));
    seen.clusters[0]
        .objects
        .iter_mut()
        .for_each(|o| o.readiness = Readiness::NotApplicable);
    let doc = build(&seen, kubernetes(), &BTreeMap::new(), &selected(&[]), None).unwrap();
    assert_eq!(doc.summary.not_checked, 2);
    assert_eq!(doc.exit(), Exit::Success);
}

/// `--package` takes the instance name or `namespace/instance`, and names
/// the packages when none matches.
#[test]
fn package_narrows_to_one_package() {
    for name in ["postgres", "db/postgres"] {
        let doc = document(&[], Some(name));
        let packages: Vec<_> = doc.clusters[0]
            .packages
            .iter()
            .map(|p| p.name.clone())
            .collect();
        assert_eq!(packages, [Some("db/postgres".to_string())]);
        assert_eq!(doc.summary.resources, 2);
    }
    let err = build(
        &shop(),
        kubernetes(),
        &BTreeMap::new(),
        &selected(&[]),
        Some("redis"),
    )
    .unwrap_err();
    assert_eq!(
        err,
        "No package 'redis' in the current deploy. Packages: db/postgres, \
         ingress/ingress-nginx, vault/vaultwarden."
    );
}

/// With many packages, a `--package` that matches none names the closest.
#[test]
fn an_unknown_package_names_the_closest_of_many() {
    let mut seen = shop();
    let template = seen.clusters[0].objects[0].clone();
    for (i, name) in ["redis", "redis-cache", "rabbitmq", "minio", "loki", "tempo"]
        .iter()
        .chain(&["mimir", "grafana", "alloy", "cilium", "kyverno"])
        .enumerate()
    {
        let mut o = template.clone();
        o.hash = format!("{i:032}");
        o.rid.name = name.to_string();
        o.package = Some(format!("apps/{name}"));
        seen.clusters[0].objects.push(o);
    }
    let err = build(
        &seen,
        kubernetes(),
        &BTreeMap::new(),
        &selected(&[]),
        Some("rediss"),
    )
    .unwrap_err();
    assert!(
        err.starts_with(
            "No package 'rediss' in the current deploy. It has 14 packages. \
             The closest names: apps/redis, apps/redis-cache,"
        ),
        "{err}"
    );
}

/// The next step is a plain deploy, which takes back fields other managers
/// changed once the plan is confirmed. It names those managers only when
/// they own fields of a changed object that Kix does not also own.
#[test]
fn the_next_step_names_the_managers_whose_fields_the_deploy_takes_back() {
    let text = |seen: &Observation| {
        let doc = build(seen, kubernetes(), &BTreeMap::new(), &selected(&[]), None).unwrap();
        text::render(&doc, text::Detail::Packages, &two_days_ago)
    };
    let changed = text(&shop());
    assert!(
        changed.contains(
            "Next: run `kix deploy shop` to restore what is missing or changed, or \
             `kix plan shop` to preview the changes first. The deploy takes back the \
             fields that kubectl-edit owns."
        ),
        "{changed}"
    );

    // kubeadm owned `data` before Kix took the object and shares it with
    // Kix, so it changed nothing and cannot conflict.
    let mut shared = shop();
    for o in &mut shared.clusters[0].objects {
        if o.rid.name == "pg-config" {
            o.content = Some(DriftVerdict::Drifted {
                foreign: vec![ForeignOwner {
                    manager: "kubeadm".into(),
                    operation: "Update".into(),
                    subresource: None,
                    time: None,
                    paths: vec!["data.max_connections".into()],
                    unshared_paths: vec![],
                }],
                unrecorded_scale: None,
            });
        }
    }
    let shared = text(&shared);
    assert!(
        shared.contains("Next: run `kix deploy shop` to restore") && !shared.contains("takes back"),
        "{shared}"
    );

    let mut scaled = shop();
    for o in &mut scaled.clusters[0].objects {
        if o.rid.name == "pg-config" {
            o.content = Some(DriftVerdict::Drifted {
                foreign: vec![],
                unrecorded_scale: None,
            });
        }
    }
    let scaled = text(&scaled);
    assert!(
        scaled.contains("Next: run `kix deploy shop` to restore"),
        "{scaled}"
    );
}

/// A record that lists no objects, with its own object gone, cannot be
/// answered.
#[test]
fn a_deploy_with_no_list_of_objects_exits_1() {
    let mut seen = shop();
    seen.clusters[0].expected_from = ExpectedFrom::Nothing;
    seen.clusters[0].objects.clear();
    let doc = build(&seen, kubernetes(), &BTreeMap::new(), &selected(&[]), None).unwrap();
    assert_eq!(doc.exit(), Exit::Failure);
}

#[test]
fn the_text_output() {
    let doc = document(&[], None);
    insta::assert_snapshot!(
        "status_text",
        text::render(&doc, text::Detail::Packages, &two_days_ago)
    );
    insta::assert_snapshot!(
        "status_text_quiet",
        text::render(&doc, text::Detail::Problems, &two_days_ago)
    );
    insta::assert_snapshot!(
        "status_text_verbose",
        text::render(&doc, text::Detail::Everything, &two_days_ago)
    );
}

/// `kix status` names the run that holds the deploy lock, and says when it
/// has probably stopped, but never waits for it.
#[test]
fn the_run_that_holds_the_lock_is_named() {
    use kix::cluster::head::{LockView, Purpose};
    let view = |since: i64| LockView {
        holder: "cli-1".into(),
        hint: "kix deploy by ana@laptop, process 7".into(),
        purpose: Purpose::Deploy,
        activation: Some("shop-new".into()),
        renewed: "2026-11-26T10:00:00.000Z".into(),
        seconds_since_renewal: Some(since),
        probably_dead: since > 30,
    };
    let mut doc = document(&[], Some("vaultwarden"));
    let cluster = doc.clusters[0].cluster.clone();
    doc.set_locks(&BTreeMap::from([(cluster.clone(), view(4))]));
    insta::assert_snapshot!(
        "status_text_locked",
        text::render(&doc, text::Detail::Packages, &two_days_ago)
    );
    doc.set_locks(&BTreeMap::from([(cluster, view(300))]));
    insta::assert_snapshot!(
        "status_text_lock_probably_dead",
        text::render(&doc, text::Detail::Packages, &two_days_ago)
    );
    let json = serde_json::to_value(&doc).unwrap();
    assert_eq!(json["clusters"][0]["lock"]["probably_dead"], true);
    assert_eq!(json["clusters"][0]["lock"]["seconds_since_renewal"], 300);
}

/// An add-on API that did not answer is named in the text, even with only
/// the problems shown, and in the JSON. An object of its group that Kix
/// could not check says why. It is a warning and leaves the exit code alone.
#[test]
fn an_unavailable_api_is_named() {
    let mut seen = shop();
    seen.unavailable = vec![kix::cluster::discovery::Unavailable {
        group: "metrics.k8s.io".into(),
        version: "v1beta1".into(),
        reason: "HTTP 503".into(),
    }];
    let admin = seen.clusters[0]
        .objects
        .iter_mut()
        .find(|o| o.rid.name == "vaultwarden-admin")
        .unwrap();
    admin.rid.group = "metrics.k8s.io".into();
    let doc = build(&seen, kubernetes(), &BTreeMap::new(), &selected(&[]), None).unwrap();
    for detail in [text::Detail::Problems, text::Detail::Packages] {
        let out = text::render(&doc, detail, &two_days_ago);
        assert!(
            out.contains("API server cannot reach metrics.k8s.io/v1beta1"),
            "{out}"
        );
    }
    let everything = text::render(&doc, text::Detail::Everything, &two_days_ago);
    assert!(
        everything.contains(
            "not checked: the Kubernetes API server cannot reach this object's API group"
        ),
        "{everything}"
    );
    assert!(
        !everything.contains("may not list its kind"),
        "{everything}"
    );
    let json = serde_json::to_value(&doc).unwrap();
    assert_eq!(
        json["unavailable"],
        serde_json::json!(["metrics.k8s.io/v1beta1"])
    );
    assert_eq!(doc.exit(), document(&[], None).exit());
    let without = serde_json::to_value(document(&[], None)).unwrap();
    assert!(without.get("unavailable").is_none());
}

#[test]
fn the_json_output() {
    let doc = document(&[], Some("vaultwarden"));
    insta::assert_snapshot!("status_json", serde_json::to_string_pretty(&doc).unwrap());
}

fn deleting(finalizer: &str) -> Deleting {
    Deleting {
        since: "2026-11-24T15:54:00Z".into(),
        finalizers: vec![finalizer.into()],
    }
}

/// An object of the build that is being deleted reports `deleting` under
/// every check, in place of `changed` and `not_ready`, and exits 2. The
/// other objects read as before.
#[test]
fn an_object_being_deleted_is_its_own_problem() {
    let mut seen = shop();
    for o in &mut seen.clusters[0].objects {
        if o.rid.name == "pg-config" {
            o.deleting = Some(deleting("example.com/hold"));
            o.readiness = Readiness::NotReady("being deleted, waiting for example.com/hold".into());
        }
    }
    for checks in [&[][..], &[StatusCheck::Presence], &[StatusCheck::Drift]] {
        let doc = build(
            &seen,
            kubernetes(),
            &BTreeMap::new(),
            &selected(checks),
            None,
        )
        .unwrap();
        let config = doc.clusters[0]
            .packages
            .iter()
            .flat_map(|p| &p.resources)
            .find(|r| r.name == "pg-config")
            .unwrap();
        assert_eq!(config.problems, [Problem::Deleting], "{checks:?}");
        assert_eq!(config.finalizers, ["example.com/hold"]);
        assert_eq!(
            config.deleting_since.as_deref(),
            Some("2026-11-24T15:54:00Z")
        );
        assert_eq!(doc.summary.deleting, 1);
        assert_eq!(doc.summary.changed, 0, "{checks:?}");
        assert_eq!(doc.exit(), Exit::StatusFoundProblem);
    }
    let doc = build(&seen, kubernetes(), &BTreeMap::new(), &selected(&[]), None).unwrap();
    assert_eq!(
        doc.summary.not_ready, 1,
        "the Deployment is still not ready"
    );
    let text = text::render(&doc, text::Detail::Problems, &two_days_ago);
    assert!(
        text.contains(
            "being deleted (started 2d0h ago), waiting for example.com/hold; run \
             `kix deploy <cluster> --reconcile` to recreate it once deletion finishes"
        ),
        "{text}"
    );

    let unchanged = document(&[], None);
    assert_eq!(unchanged.summary.deleting, 0);
    assert!(unchanged.clusters[0].leaving.is_empty());
}

/// An object that left the build and is still being deleted is listed
/// apart from the build's objects, counts as a problem, and follows
/// `--package`.
#[test]
fn an_object_that_left_the_build_and_is_being_deleted_is_listed() {
    let mut seen = shop();
    seen.clusters[0].leaving = vec![Leaving {
        rid: ResourceId::new("keda.sh", "ScaledObject", "db", "worker"),
        package: Some("db/postgres".into()),
        deleting: deleting("finalizer.keda.sh"),
    }];
    let doc = build(&seen, kubernetes(), &BTreeMap::new(), &selected(&[]), None).unwrap();
    assert_eq!(doc.summary.leaving, 1);
    assert_eq!(
        doc.summary.resources, 8,
        "not counted as a resource of the build"
    );
    let leaving = &doc.clusters[0].leaving[0];
    assert_eq!(
        (
            leaving.group.as_str(),
            leaving.kind.as_str(),
            leaving.name.as_str()
        ),
        ("keda.sh", "ScaledObject", "worker")
    );
    assert_eq!(leaving.finalizers, ["finalizer.keda.sh"]);
    let text = text::render(&doc, text::Detail::Packages, &two_days_ago);
    assert!(
        text.contains(
            "Not in the current deploy, still being deleted\n  ScaledObject.keda.sh db/worker  \
             being deleted (started 2d0h ago), waiting for finalizer.keda.sh"
        ),
        "{text}"
    );
    assert!(
        text.contains("1 object not in the current deploy is still being deleted."),
        "{text}"
    );

    // Only the package's own objects are listed.
    let one = build(
        &seen,
        kubernetes(),
        &BTreeMap::new(),
        &selected(&[]),
        Some("postgres"),
    )
    .unwrap();
    assert_eq!(one.summary.leaving, 1);
    assert_eq!(one.exit(), Exit::StatusFoundProblem);
    let other = build(
        &seen,
        kubernetes(),
        &BTreeMap::new(),
        &selected(&[]),
        Some("ingress-nginx"),
    )
    .unwrap();
    assert_eq!(other.summary.leaving, 0);
    assert!(other.clusters[0].leaving.is_empty());
    assert_eq!(other.exit(), Exit::Success);
}

/// A deploy that stopped after the current one and left objects holding
/// what it applied is a problem: the cluster runs two builds. `kix status`
/// names each stopped deploy, when it stopped, and how many objects still
/// hold its writes, and exits 2 for a failed one. A stopped deploy none of
/// whose writes remain is named and is not a problem, and neither is a
/// `Partial` record that a deploy with `--only` left.
#[test]
fn stopped_deploys_whose_writes_remain_are_reported() {
    use kix::cluster::activation::PartialDeploy;
    let mut seen = shop();
    let view = &mut seen.clusters[0];
    view.objects
        .retain(|o| o.package.as_deref() == Some("ingress/ingress-nginx"));
    view.objects
        .iter_mut()
        .for_each(|o| o.readiness = Readiness::Ready);
    let failed = Record {
        name: "shop-zahi2s0k3wwq".into(),
        phase: "Failed".into(),
        identity_hash: Some(h('z')),
        failed_at: Some("2026-11-20T10:00:00Z".into()),
        failure_reason: Some("1 resource failed: Job/migrate@app\n  details".into()),
        ..Record::default()
    };
    let partial = Record {
        name: "shop-0nly0nly0nly".into(),
        phase: "Partial".into(),
        identity_hash: Some(h('o')),
        partial: Some(PartialDeploy {
            only: vec!["app/api".into()],
            at: Some("2026-11-21T10:00:00Z".into()),
        }),
        ..Record::default()
    };
    view.failed = Some(FailedDeploy {
        record: failed.clone(),
        objects: vec![],
    });
    view.stopped = vec![
        StoppedDeploy {
            record: failed.clone(),
            written: Some(40),
        },
        StoppedDeploy {
            record: partial,
            written: Some(0),
        },
    ];
    let doc = build(&seen, kubernetes(), &BTreeMap::new(), &selected(&[]), None).unwrap();
    assert_eq!(doc.summary.stopped_deploys, 1);
    assert_eq!(doc.summary.failed_deploys, 1);
    assert_eq!(doc.exit(), Exit::StatusFoundProblem);
    let json = serde_json::to_value(&doc).unwrap();
    assert_eq!(
        json["clusters"][0]["stopped_deploys"],
        serde_json::json!([
            {
                "name": "shop-zahi2s0k3wwq",
                "phase": "Failed",
                "identity_hash": h('z'),
                "stopped_at": "2026-11-20T10:00:00Z",
                "reason": "1 resource failed: Job/migrate@app\n  details",
                "only": [],
                "objects_written": 40,
            },
            {
                "name": "shop-0nly0nly0nly",
                "phase": "Partial",
                "identity_hash": h('o'),
                "stopped_at": "2026-11-21T10:00:00Z",
                "reason": null,
                "only": ["app/api"],
                "objects_written": 0,
            },
        ])
    );
    insta::assert_snapshot!(
        "status_text_stopped_deploys",
        text::render(&doc, text::Detail::Packages, &two_days_ago)
    );

    let quiet = text::render(&doc, text::Detail::Problems, &two_days_ago);
    assert!(quiet.contains("shop-zahi2s0k3wwq"), "{quiet}");
    assert!(
        !quiet.contains("shop-0nly0nly0nly"),
        "-q leaves out a deploy none of whose writes remain: {quiet}"
    );

    seen.clusters[0].failed = None;
    seen.clusters[0].stopped[0].written = Some(0);
    let doc = build(&seen, kubernetes(), &BTreeMap::new(), &selected(&[]), None).unwrap();
    assert_eq!(doc.exit(), Exit::Success);
    let text = text::render(&doc, text::Detail::Packages, &two_days_ago);
    assert!(!text.contains("Next:"), "{text}");

    // A deploy with `--only` is deliberate: its writes are reported and do
    // not change the exit status, and `-q` leaves it out.
    seen.clusters[0].stopped[1].written = Some(5);
    let doc = build(&seen, kubernetes(), &BTreeMap::new(), &selected(&[]), None).unwrap();
    assert_eq!(doc.summary.stopped_deploys, 0);
    assert_eq!(doc.exit(), Exit::Success);
    let text = text::render(&doc, text::Detail::Packages, &two_days_ago);
    assert!(
        text.contains("5 objects on the cluster still have its changes"),
        "{text}"
    );
    assert!(
        text.contains(
            "Next: run `kix deploy shop` to deploy the rest of the build, or to deploy your current configuration if it has changed."
        ),
        "{text}"
    );
    assert!(!text.contains("fix what caused the failure"), "{text}");
    let quiet = text::render(&doc, text::Detail::Problems, &two_days_ago);
    assert!(!quiet.contains("shop-0nly0nly0nly"), "{quiet}");

    // A deploy whose revisions cannot say what it applied still asks for
    // a deploy. A reason that ends in a full stop does not get a second one.
    seen.clusters[0].stopped[0].written = None;
    seen.clusters[0].stopped[0].record.failure_reason = Some("The Job failed.".into());
    let doc = build(&seen, kubernetes(), &BTreeMap::new(), &selected(&[]), None).unwrap();
    let text = text::render(&doc, text::Detail::Packages, &two_days_ago);
    assert!(text.contains("fix what caused the failure"), "{text}");
    assert!(text.contains(": The Job failed. Kix cannot tell"), "{text}");
}

/// A deploy that failed after the current one is the headline, its own
/// objects are checked, and the command exits 2 even when every object of
/// the current deploy is fine.
#[test]
fn a_deploy_that_failed_after_the_current_one_is_reported() {
    let mut seen = shop();
    let view = &mut seen.clusters[0];
    view.objects
        .retain(|o| o.package.as_deref() == Some("ingress/ingress-nginx"));
    view.objects
        .iter_mut()
        .for_each(|o| o.readiness = Readiness::Ready);
    let healthy = build(&seen, kubernetes(), &BTreeMap::new(), &selected(&[]), None).unwrap();
    assert_eq!(healthy.exit(), Exit::Success);

    let mut pending = object(
        'p',
        "Service",
        "ingress",
        "pending",
        Some("ingress/ingress-nginx"),
        Presence::Present,
    );
    pending.readiness =
        Readiness::NotReady("no load balancer address in status.loadBalancer.ingress yet".into());
    seen.clusters[0].failed = Some(FailedDeploy {
        record: Record {
            name: "shop-9a8b7c6d5e4f".into(),
            phase: "Failed".into(),
            failed_at: Some("2026-11-12T10:00:00Z".into()),
            failure_reason: Some("1 resource failed: Service/pending@ingress".into()),
            ..Record::default()
        },
        objects: vec![pending],
    });
    let doc = build(&seen, kubernetes(), &BTreeMap::new(), &selected(&[]), None).unwrap();
    assert_eq!(doc.summary.failed_deploys, 1);
    assert_eq!(doc.exit(), Exit::StatusFoundProblem);
    let failed = doc.clusters[0].failed_deploy.as_ref().unwrap();
    assert_eq!(failed.summary.not_ready, 1);
    assert_eq!(
        doc.summary.not_ready, 0,
        "objects of the failed deploy are counted apart"
    );
    insta::assert_snapshot!(
        "status_text_failed_deploy",
        text::render(&doc, text::Detail::Packages, &two_days_ago)
    );
}
