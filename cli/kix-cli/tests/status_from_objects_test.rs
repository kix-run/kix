//! `kix status --from-objects`: status read from saved objects, with no
//! cluster and no kubeconfig.

mod common;

use assert_cmd::Command;
use kix::cluster::fake_api::FakeApi;
use kix::cluster::tenancy_fixture::{Rec, Written, state};
use kix::manifest::lifecycle::PHASE_ACTIVE;
use serde_json::{Value, json};

fn kix() -> Command {
    let mut cmd = Command::cargo_bin("kix").unwrap();
    cmd.env("NO_COLOR", "true");
    // A kubeconfig that names no cluster: any attempt to reach one fails.
    cmd.env("KUBECONFIG", "/dev/null");
    cmd.env_remove("KUBE_CONTEXT");
    cmd
}

/// The objects of a cluster where Kix cluster `a` deploys `web` and `gone`,
/// and `gone` is not on the cluster, as `kubectl get -o json` lists them.
fn saved_list() -> Value {
    let recs = [Rec {
        name: "a-cur",
        cluster: "a",
        hash: "acur",
        phase: PHASE_ACTIVE,
        current: true,
        objects: &["web", "gone"],
        ..Rec::default()
    }];
    let mut state = state(&recs, |_| Written::Revisions);
    state.objects.retain(|o| o["metadata"]["name"] != "gone");
    let api = FakeApi::new(state.all());
    json!({ "apiVersion": "v1", "kind": "List", "items": api.objects() })
}

fn resource<'a>(doc: &'a Value, name: &str) -> &'a Value {
    doc["clusters"][0]["packages"]
        .as_array()
        .unwrap()
        .iter()
        .flat_map(|p| p["resources"].as_array().unwrap())
        .find(|r| r["name"] == name)
        .unwrap_or_else(|| panic!("no resource {name} in {doc}"))
}

/// A saved `List` gives the status of each object, keyed by uid, and
/// the command exits 2 for the missing one, as it does on a live cluster.
#[test]
fn status_reads_a_saved_list() {
    let dir = common::tempdir();
    let path = dir.path().join("cluster.json");
    std::fs::write(&path, saved_list().to_string()).unwrap();
    let out = kix()
        .current_dir(dir.path())
        .args(["status", "a", "-o", "json", "--from-objects"])
        .arg(&path)
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(2), "{stderr}");
    let doc: Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(
        doc["kubernetes"]["from_objects"],
        json!([path.display().to_string()])
    );
    assert_eq!(doc["kubernetes"]["context"], Value::Null);
    let web = resource(&doc, "web");
    assert_eq!(web["uid"], "uid-web");
    assert_eq!(web["present"], "yes");
    assert_eq!(web["placement"], "instance");
    assert_eq!(web["instance"], "d/app");
    assert_eq!(web["records"], json!(["a-cur"]));
    assert_eq!(web["applied_hash"], "applied-h-web");
    let gone = resource(&doc, "gone");
    assert_eq!(gone["present"], "no");
    assert_eq!(gone["uid"], Value::Null);
}

/// `-` reads the saved objects from standard input. A kind the saved
/// objects hold none of is not checked, with the reason.
#[test]
fn status_reads_standard_input_and_skips_kinds_it_was_not_given() {
    let mut list = saved_list();
    list["items"]
        .as_array_mut()
        .unwrap()
        .retain(|o| o["kind"] != "ConfigMap");
    // The records carry no managedFields in this fixture, and Kix refuses
    // objects that all lack them, as `kubectl get` saves them by default.
    list["items"].as_array_mut().unwrap().push(json!({
        "apiVersion": "v1",
        "kind": "Namespace",
        "metadata": {
            "name": "d",
            "managedFields": [{ "manager": "kubectl", "operation": "Apply", "apiVersion": "v1" }],
        },
    }));
    let out = kix()
        .args(["status", "a", "-o", "json", "--from-objects", "-"])
        .write_stdin(list.to_string())
        .output()
        .unwrap();
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(0), "{stderr}");
    let doc: Value = serde_json::from_slice(&out.stdout).unwrap();
    let web = resource(&doc, "web");
    assert_eq!(web["present"], "unknown");
    assert_eq!(web["not_checked"], true);
    assert_eq!(
        web["not_checked_reason"],
        "the saved objects hold no ConfigMap objects"
    );

    let out = kix()
        .args(["status", "a", "--from-objects", "-"])
        .write_stdin(list.to_string())
        .output()
        .unwrap();
    let text = String::from_utf8_lossy(&out.stdout);
    assert!(text.contains("(saved objects: -)"), "{text}");
    assert!(
        text.contains("The saved objects hold no ConfigMap objects"),
        "{text}"
    );
}

/// A cluster the saved objects hold no deploy of is an error that names the
/// clusters they hold.
#[test]
fn status_names_the_clusters_the_saved_objects_hold() {
    kix()
        .args(["status", "b", "--from-objects", "-"])
        .write_stdin(saved_list().to_string())
        .assert()
        .code(1)
        .stderr(predicates::str::contains(
            "Kix cluster 'b' has no current deploy in the saved objects (-)",
        ))
        .stderr(predicates::str::contains(
            "Kix clusters with a deploy there: a.",
        ));
}
