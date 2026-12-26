use super::*;
use crate::cluster::activation::Records;
use crate::cluster::discovery::{discover_available, discover_resources};
use crate::cluster::fake_api::FakeApi;
use crate::cluster::observe::{Observation, ObserveScope, Presence, observe};
use crate::cluster::tenancy_fixture::{Rec, Written, state};
use crate::manifest::lifecycle::PHASE_ACTIVE;

/// Two Kix clusters read from revisions. Cluster `a` deploys `web` and
/// `gone`, and `gone` is not on the cluster. A Deployment that carries Kix's
/// label and that no Kix field manager wrote stands for a copy.
fn fake() -> FakeApi {
    let recs = [
        Rec {
            name: "a-cur",
            cluster: "a",
            hash: "acur",
            phase: PHASE_ACTIVE,
            current: true,
            objects: &["web", "gone"],
            ..Rec::default()
        },
        Rec {
            name: "b-cur",
            cluster: "b",
            hash: "bcur",
            phase: PHASE_ACTIVE,
            current: true,
            objects: &["theirs"],
            ..Rec::default()
        },
    ];
    let mut state = state(&recs, |_| Written::Revisions);
    state.objects.retain(|o| o["metadata"]["name"] != "gone");
    let mut objects = state.all();
    objects.push(json!({
        "apiVersion": "apps/v1",
        "kind": "Deployment",
        "metadata": {
            "name": "copied",
            "namespace": "d",
            "labels": { "app.kubernetes.io/managed-by": "kix" },
        },
    }));
    FakeApi::new(objects)
}

async fn observe_live(api: &FakeApi) -> Observation {
    let client = api.client();
    let discovery = discover_resources(&client).await.unwrap();
    let records = Records::open(&client, &discovery).unwrap();
    observe(&client, &discovery, &records, ObserveScope::All)
        .await
        .unwrap()
}

async fn observe_saved(saved: &SavedObjects) -> Observation {
    let client = saved.client();
    let discovery = discover_available(&client).await.unwrap().partial();
    let records = Records::open(&client, &discovery).unwrap();
    observe(&client, &discovery, &records, ObserveScope::All)
        .await
        .unwrap()
}

/// `kix status` gives the same answer from a saved `List` of a cluster's
/// objects as from the cluster itself.
#[tokio::test]
async fn a_saved_list_gives_the_answer_the_live_cluster_gives() {
    let api = fake();
    let live = observe_live(&api).await;
    let list = json!({ "apiVersion": "v1", "kind": "List", "items": api.objects() });
    let saved = observe_saved(&SavedObjects::of_values([list])).await;
    assert_eq!(
        format!("{:?}", saved.clusters),
        format!("{:?}", live.clusters)
    );
    assert_eq!(saved.copies, live.copies);
    assert_eq!(saved.problems, live.problems);

    let view = &saved.clusters[0];
    let web = view.objects.iter().find(|o| o.rid.name == "web").unwrap();
    assert_eq!(web.presence, Presence::Present);
    assert!(web.uid.is_some());
    assert_eq!(web.records, ["a-cur"]);
    let gone = view.objects.iter().find(|o| o.rid.name == "gone").unwrap();
    assert_eq!(gone.presence, Presence::Missing);
    assert_eq!(gone.uid, None);
    assert_eq!(saved.copies.len(), 1);
    assert_eq!(saved.copies[0].rid.name, "copied");
}

/// The saved objects decide which kinds Kix can check. An object of a kind
/// the files hold none of is not checked, with the reason, rather than
/// missing.
#[tokio::test]
async fn an_object_of_a_kind_the_saved_objects_lack_is_not_checked() {
    let api = fake();
    let without_config_maps: Vec<Value> = api
        .objects()
        .into_iter()
        .filter(|o| o["kind"] != "ConfigMap")
        .collect();
    let seen = observe_saved(&SavedObjects::of_values(without_config_maps)).await;
    let view = seen.clusters.iter().find(|c| c.cluster == "a").unwrap();
    for object in &view.objects {
        assert_eq!(object.presence, Presence::Unknown, "{}", object.rid.name);
        assert_eq!(
            object.unread.as_deref(),
            Some("the saved objects hold no ConfigMap objects")
        );
    }
}

/// The server inside the process refuses every request that would change
/// something, and answers a kind it does not hold with 404.
#[test]
fn the_saved_objects_server_is_read_only() {
    let server = Server {
        served: SavedObjects::of_values([]).served(),
        objects: Vec::new(),
    };
    let (code, _) = server.answer(
        &http::Method::DELETE,
        "/api/v1/namespaces/d/configmaps/x",
        "",
        false,
    );
    assert_eq!(code, 405);
    let (code, _) = server.answer(
        &http::Method::GET,
        "/api/v1/namespaces/d/configmaps",
        "",
        false,
    );
    assert_eq!(code, 404);
    let (code, list) = server.answer(
        &http::Method::GET,
        &format!("/apis/{}/v1alpha1/activations", keys::GROUP),
        "",
        false,
    );
    let list: Value = serde_json::from_str(&list).unwrap();
    assert_eq!(
        (code, list["items"].as_array().map(Vec::len)),
        (200, Some(0))
    );
}

/// A LIST selects by every kind of label selector term Kubernetes has, as
/// the client sends it, URL-encoded.
#[test]
fn a_list_selects_by_label_and_field() {
    let pod = |name: &str, app: &str| {
        json!({
            "apiVersion": "v1",
            "kind": "Pod",
            "metadata": { "name": name, "namespace": "d", "labels": { "app": app, "tier": "web" } },
        })
    };
    let saved = SavedObjects::of_values([pod("a", "shop"), pod("b", "blog"), pod("c", "docs")]);
    let server = Server {
        served: saved.served(),
        objects: saved.objects.clone(),
    };
    let names = |query: &str| -> Vec<String> {
        let (code, list) = server.answer(
            &http::Method::GET,
            "/api/v1/namespaces/d/pods",
            query,
            false,
        );
        assert_eq!(code, 200, "{list}");
        let list: Value = serde_json::from_str(&list).unwrap();
        list["items"]
            .as_array()
            .unwrap()
            .iter()
            .map(|p| p["metadata"]["name"].as_str().unwrap().to_string())
            .collect()
    };
    assert_eq!(names("labelSelector=app%3Dshop"), ["a"]);
    assert_eq!(names("labelSelector=app%21%3Dshop%2Ctier"), ["b", "c"]);
    assert_eq!(names("labelSelector=app+in+%28shop%2Cdocs%29"), ["a", "c"]);
    assert_eq!(
        names("labelSelector=app+notin+%28shop%29%2C%21missing"),
        ["b", "c"]
    );
    assert_eq!(names("fieldSelector=metadata.name%3Db"), ["b"]);
    let (code, _) = server.answer(
        &http::Method::GET,
        "/api/v1/namespaces/d/pods",
        "fieldSelector=status.phase%3DRunning",
        false,
    );
    assert_eq!(code, 400);
}

/// Kix reads a `List`, several YAML documents, and a folder of files. A
/// later copy of an object replaces an earlier one.
#[test]
fn saved_objects_come_from_lists_documents_and_folders() {
    let dir = tempfile::tempdir().unwrap();
    let cm = |name: &str, v: &str| json!({ "apiVersion": "v1", "kind": "ConfigMap", "metadata": { "name": name, "namespace": "d" }, "data": { "v": v } });
    let list =
        json!({ "apiVersion": "v1", "kind": "List", "items": [cm("one", "1"), cm("two", "1")] });
    std::fs::write(dir.path().join("a.json"), list.to_string()).unwrap();
    std::fs::write(
        dir.path().join("b.yaml"),
        "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: two, namespace: d}\ndata: {v: '2'}\n---\napiVersion: v1\nkind: ConfigMap\nmetadata: {name: three, namespace: d}\n",
    )
    .unwrap();
    std::fs::write(dir.path().join("notes.txt"), "not read").unwrap();
    std::fs::write(
        dir.path().join("c.json"),
        json!({ "apiVersion": "v1", "kind": "Namespace", "metadata": { "name": "d", "managedFields": [] } })
            .to_string(),
    )
    .unwrap();
    let saved = SavedObjects::read(&[dir.path().to_path_buf()]).unwrap();
    let objects = saved.objects();
    let names: Vec<(&str, &str)> = objects
        .iter()
        .map(|o| {
            (
                o["metadata"]["name"].as_str().unwrap(),
                o["data"]["v"].as_str().unwrap_or_default(),
            )
        })
        .collect();
    assert_eq!(
        names,
        [("one", "1"), ("two", "2"), ("three", ""), ("d", "")]
    );
    assert_eq!(saved.sources(), [dir.path().display().to_string()]);

    let without_fields = dir.path().join("without-fields.json");
    std::fs::write(&without_fields, cm("one", "1").to_string()).unwrap();
    let err = SavedObjects::read(&[without_fields]).unwrap_err();
    assert!(err.to_string().contains("--show-managed-fields"), "{err}");

    let bare = dir.path().join("bare.json");
    std::fs::write(
        &bare,
        r#"{"kind": "List", "items": [{"metadata": {"name": "x"}}]}"#,
    )
    .unwrap();
    let err = SavedObjects::read(&[bare]).unwrap_err();
    assert!(err.to_string().contains("Object 1 of"), "{err}");
}

/// A pipe, such as `<(kubectl get ...)` gives, can be read only once, and
/// Kix reads every form of saved objects from it.
#[cfg(unix)]
#[test]
fn saved_objects_come_from_a_pipe() {
    use std::io::Write;
    use std::os::fd::AsRawFd;

    let one = json!({
        "apiVersion": "v1",
        "kind": "Namespace",
        "metadata": { "name": "d", "managedFields": [] },
    });
    let list = json!({ "apiVersion": "v1", "kind": "List", "items": [one] });
    let yaml = "apiVersion: v1\nkind: Namespace\nmetadata: {name: d, managedFields: []}\n";
    for text in [one.to_string(), list.to_string(), yaml.to_string()] {
        let (reader, mut writer) = std::io::pipe().unwrap();
        writer.write_all(text.as_bytes()).unwrap();
        drop(writer);
        let path = PathBuf::from(format!("/dev/fd/{}", reader.as_raw_fd()));
        let saved = SavedObjects::read(&[path]).unwrap();
        assert_eq!(saved.objects().len(), 1, "{text}");
        assert_eq!(saved.objects()[0]["metadata"]["name"], "d");
    }
}
