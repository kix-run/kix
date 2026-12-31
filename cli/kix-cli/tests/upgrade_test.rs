//! `kix upgrade` against a release site and a data directory in temporary
//! directories. Each released Kix is a shell script that lists the
//! project's clusters from `fake/clusters.json`, and exports a cluster by
//! copying `fake/out-<version>/<cluster>` (or `fake/out`). A file
//! `fake/fail-<version>` makes that version's builds fail, and
//! `fake/fail-<version>-<cluster>` makes one cluster's build fail. It lists a
//! cluster's image options from `fake/options-<version>-<cluster>.json`, and
//! fails like an older Kix without that file. The project's
//! Kix library is a local Git repository with a tag for each version, so
//! the tests need no network. They need a Kix runtime (`KIX_RUNTIME_DIR` in
//! the development shell), since Kix pins the library with Nix.

mod common;

use std::path::{Path, PathBuf};

use assert_cmd::Command;
use base64::Engine;
use predicates::prelude::*;
use ring::signature::{Ed25519KeyPair, KeyPair};
use sha2::{Digest, Sha256};

const FAKE: &str = r#"#!/bin/sh
V=__VERSION__
flake=""
while [ $# -gt 0 ]; do
  case "$1" in
    --flake) flake="$2"; shift 2 ;;
    -o) shift 2 ;;
    *) break ;;
  esac
done
f="$flake/fake"
echo "$V $*" >> "$f/calls.log"
case "$1" in
  list)
    if [ "$2" = image-options ]; then
      [ -e "$f/options-$V-$3.json" ] || exit 2
      cat "$f/options-$V-$3.json"
    else
      cat "$f/clusters.json"
    fi ;;
  export)
    c="$2"; out="$4"
    if [ -e "$f/fail-$V" ] || [ -e "$f/fail-$V-$c" ]; then
      echo "error: [K0001] cluster $c sets replicaCount, which Kix $V renamed" >&2
      exit 1
    fi
    src="$f/out-$V"; [ -d "$src" ] || src="$f/out"
    mkdir -p "$out"; cp -R "$src/$c/." "$out/" ;;
  *) echo "fake kix $V: $*" ;;
esac
"#;

struct Setup {
    _tmp: common::TempDir,
    data: PathBuf,
    project: PathBuf,
    site: PathBuf,
    cache: PathBuf,
    signer: Ed25519KeyPair,
    /// The url of the library repository.
    library: String,
}

impl Setup {
    /// A project on Kix 9.1.0 with clusters `east` and `west`, which install
    /// Kix's packages `web` (as the instance `frontend`) and `db`, and the
    /// project's own package `site`.
    fn new() -> Self {
        let tmp = common::tempdir();
        let root = tmp.path().canonicalize().unwrap();
        let library = library_repo(&root.join("library"), LIBRARY_VERSIONS);
        let s = Setup {
            library,
            data: root.join("data"),
            project: root.join("project"),
            site: root.join("site"),
            cache: root.join("cache"),
            signer: {
                let rng = ring::rand::SystemRandom::new();
                let pkcs8 = Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
                Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap()
            },
            _tmp: tmp,
        };
        for d in [&s.data, &s.site, &s.cache] {
            std::fs::create_dir_all(d).unwrap();
        }
        s.pin_to("9.1.0");
        s.write("fake/clusters.json", r#"["east", "west"]"#);
        for cluster in ["east", "west"] {
            s.instance("out", cluster, "frontend", Some("web"));
            s.instance("out", cluster, "db", Some("db"));
            s.instance("out", cluster, "site", None);
            s.manifest("out", cluster, "Deployment", "web", "web", "image: web:1");
            s.manifest(
                "out",
                cluster,
                "ClusterRole",
                "db-reader",
                "db",
                "rules: []",
            );
        }
        s
    }

    fn write(&self, rel: &str, text: &str) {
        let path = self.project.join(rel);
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, text).unwrap();
    }

    fn read(&self, rel: &str) -> String {
        std::fs::read_to_string(self.project.join(rel)).unwrap()
    }

    /// Write a flake.nix whose `kix` input is `url` and lock it.
    fn flake(&self, url: &str) {
        self.write("flake.nix", &project_flake(&[("kix", url)]));
        lock_flake(&self.project);
    }

    /// Pin the project to the library tag of `version`, as a person would.
    fn pin_to(&self, version: &str) {
        self.flake(&format!("{}?ref=refs/tags/v{version}", self.library));
    }

    /// Return the version the project's flake.lock pins.
    fn pinned(&self) -> String {
        match kix::flake_lock::project_kix(&self.project, &[]) {
            Ok(kix::flake_lock::ProjectKix::Release(v)) => v.release(),
            other => panic!("flake.lock pins no release: {other:?}"),
        }
    }

    /// Write one exported object of `cluster` under `fake/<out>`.
    fn manifest(
        &self,
        out: &str,
        cluster: &str,
        kind: &str,
        name: &str,
        package: &str,
        spec: &str,
    ) {
        let namespace = if kind == "ClusterRole" {
            "_cluster"
        } else {
            "shop"
        };
        let api_version = match kind {
            "ClusterRole" => "rbac.authorization.k8s.io/v1",
            "Deployment" => "apps/v1",
            _ => "v1",
        };
        let ns_line = if kind == "ClusterRole" {
            String::new()
        } else {
            "  namespace: shop\n".to_string()
        };
        self.write(
            &format!("fake/{out}/{cluster}/{namespace}/{kind}-{name}.yaml"),
            &format!(
                "apiVersion: {api_version}\nkind: {kind}\nmetadata:\n  name: {name}\n{ns_line}  annotations:\n    {key}: {package}\nspec:\n  {spec}\n",
                key = kix::manifest::keys::PACKAGE
            ),
        );
    }

    /// Write the PackageInstance of the instance `name` of `cluster` under
    /// `fake/<out>`. It runs Kix's package `package`, or a project's own
    /// package when `package` is `None`.
    fn instance(&self, out: &str, cluster: &str, name: &str, package: Option<&str>) {
        let package = package
            .map(|p| format!("  package: {p}\n"))
            .unwrap_or_default();
        self.write(
            &format!("fake/{out}/{cluster}/shop/PackageInstance-{name}.yaml"),
            &format!(
                "apiVersion: {}\nkind: PackageInstance\nmetadata:\n  name: {name}\n  namespace: shop\nspec:\n  instanceName: {name}\n  namespaceName: shop\n{package}",
                kix::manifest::keys::API_VERSION
            ),
        );
    }

    /// Copy `fake/out` to `fake/out-<version>` so a test can change one
    /// version's builds.
    fn out_for(&self, version: &str) {
        let from = self.project.join("fake/out");
        let to = self.project.join(format!("fake/out-{version}"));
        copy_dir(&from, &to);
    }

    fn calls(&self) -> String {
        std::fs::read_to_string(self.project.join("fake/calls.log")).unwrap_or_default()
    }

    fn kix(&self) -> Command {
        let mut cmd = Command::new(assert_cmd::cargo::cargo_bin("kix"));
        cmd.env("NO_COLOR", "true")
            .env("KIX_DATA_DIR", &self.data)
            .env("KIX_RELEASE_SOURCE", &self.site)
            .env(
                "KIX_RELEASE_TEST_KEY",
                hex(self.signer.public_key().as_ref()),
            )
            .env("XDG_CACHE_HOME", &self.cache)
            .env_remove("KIX_SELECTED_BY")
            .env_remove("KIX_AUTO_INSTALL")
            .env_remove("KIX_FLAKE")
            .arg("--flake")
            .arg(&self.project);
        cmd
    }

    fn upgrade(&self, args: &[&str]) -> (i32, String) {
        let out = self.kix().arg("upgrade").args(args).output().unwrap();
        let text = format!(
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        );
        (out.status.code().unwrap_or(-1), text)
    }

    /// Run `kix upgrade -o json` with `args`, and return its exit code, the
    /// document on stdout, and what it printed for a person.
    fn report(&self, args: &[&str]) -> (i32, serde_json::Value, String) {
        let out = self
            .kix()
            .args(["-o", "json", "upgrade"])
            .args(args)
            .output()
            .unwrap();
        let (stdout, stderr) = (
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr).into_owned(),
        );
        let json = serde_json::from_str(&stdout)
            .unwrap_or_else(|e| panic!("stdout is not one document: {e}\n{stdout}\n{stderr}"));
        (out.status.code().unwrap_or(-1), json, stderr)
    }

    fn state(&self) -> serde_json::Value {
        serde_json::from_str(&self.read("kix-upgrade.json")).unwrap()
    }

    fn installed(&self) -> Vec<String> {
        let mut v: Vec<String> = std::fs::read_dir(&self.data)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .filter(|n| n.chars().next().is_some_and(|c| c.is_ascii_digit()))
            .collect();
        v.sort();
        v
    }

    /// Publish a fake Kix `version` of `date` on the site, with `records` as
    /// its change records, or none when `records` is `None`.
    fn publish(&self, version: &str, date: &str, records: Option<serde_json::Value>) {
        let system = kix::release::system().unwrap();
        let file = format!("kix-{system}.tar.gz");
        let download = self.site.join("download").join(version);
        std::fs::create_dir_all(&download).unwrap();
        let archive = download.join(&file);
        let script = FAKE.replace("__VERSION__", version);
        let gz = flate2::write::GzEncoder::new(
            std::fs::File::create(&archive).unwrap(),
            flate2::Compression::fast(),
        );
        let mut tar = tar::Builder::new(gz);
        let mut header = tar::Header::new_gnu();
        header.set_size(script.len() as u64);
        header.set_mode(0o755);
        tar.append_data(
            &mut header,
            format!("kix-{version}-{system}/bin/kix"),
            script.as_bytes(),
        )
        .unwrap();
        tar.into_inner().unwrap().finish().unwrap();

        let mut sums = format!(
            "{}  {file}\n",
            hex(&Sha256::digest(std::fs::read(&archive).unwrap()))
        );
        if let Some(mut records) = records {
            // The script always writes these two fields.
            for r in records.as_array_mut().unwrap() {
                for key in ["touchesData", "requiredStop"] {
                    if r.get(key).is_none() {
                        r[key] = serde_json::json!(false);
                    }
                }
            }
            let doc = serde_json::json!({
                "schema": kix::changes::SCHEMA,
                "version": version,
                "records": records,
            })
            .to_string();
            let name = format!("kix-{version}-changes.json");
            std::fs::write(download.join(&name), &doc).unwrap();
            sums.push_str(&format!(
                "{}  {name}\n",
                hex(&Sha256::digest(doc.as_bytes()))
            ));
        }
        let releases = self.site.join("releases").join(format!("v{version}"));
        std::fs::create_dir_all(&releases).unwrap();
        std::fs::write(releases.join("SHA256SUMS"), &sums).unwrap();
        std::fs::write(
            releases.join("SHA256SUMS.sig"),
            self.signature(sums.as_bytes(), "kix-release-signature v1"),
        )
        .unwrap();

        let index_path = self.site.join("releases").join("index.json");
        let mut index: serde_json::Value = std::fs::read_to_string(&index_path)
            .map(|t| serde_json::from_str(&t).unwrap())
            .unwrap_or_else(|_| serde_json::json!({"latest": null, "releases": []}));
        index["latest"] = serde_json::json!(version);
        index["releases"]
            .as_array_mut()
            .unwrap()
            .push(serde_json::json!({
                "version": version,
                "date": date,
                "systems": [system],
                "sums": format!("/releases/v{version}/SHA256SUMS"),
                "signature": format!("/releases/v{version}/SHA256SUMS.sig"),
                "download": format!("/download/{version}/"),
            }));
        let now = chrono::Utc::now();
        let stamp =
            |t: chrono::DateTime<chrono::Utc>| t.to_rfc3339_opts(chrono::SecondsFormat::Secs, true);
        index["generated"] = serde_json::json!(stamp(now));
        index["expires"] = serde_json::json!(stamp(now + chrono::Duration::days(7)));
        let bytes = index.to_string();
        std::fs::write(&index_path, &bytes).unwrap();
        std::fs::write(
            index_path.with_extension("json.sig"),
            self.signature(bytes.as_bytes(), "kix-index-signature v1"),
        )
        .unwrap();
    }

    /// Return a signature file over `bytes` that starts with `header`.
    fn signature(&self, bytes: &[u8], header: &str) -> String {
        let key: [u8; 32] = self.signer.public_key().as_ref().try_into().unwrap();
        format!(
            "{header}\nkeyid={}\nsignature={}\n",
            kix::release::verify::keyid(&key),
            base64::engine::general_purpose::STANDARD.encode(self.signer.sign(bytes).as_ref())
        )
    }

    /// Publish 9.1.0, 9.2.0, 9.2.1, and 9.3.0, each dated long ago. 9.2.0
    /// renames an option of `web` (K0001) and the flag `--old-flag`. 9.2.1
    /// has no change records. `extra` adds records to 9.3.0.
    fn releases(&self, extra: Vec<serde_json::Value>) {
        self.publish("9.1.0", "2026-01-01", Some(serde_json::json!([])));
        self.publish(
            "9.2.0",
            "2026-02-01",
            Some(serde_json::json!([{
                "name": "rename-replica-count",
                "kind": "error",
                "id": "K0001",
                "packages": ["web"],
                "cli": ["--old-flag"],
                "body": "`web` renames `replicaCount` to `replicas`. Set `replicas` instead.",
            }, {
                "name": "echo-only",
                "kind": "error",
                "id": "K0002",
                "packages": ["echo-server"],
                "body": "`echo-server` renames `port`.",
            }, {
                "name": "new-thing",
                "kind": "added",
                "body": "A new thing.",
            }])),
        );
        self.publish("9.2.1", "2026-02-10", None);
        self.publish("9.3.0", "2026-03-01", Some(serde_json::Value::Array(extra)));
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn copy_dir(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).unwrap();
    for entry in std::fs::read_dir(from).unwrap() {
        let entry = entry.unwrap();
        let dest = to.join(entry.file_name());
        if entry.path().is_dir() {
            copy_dir(&entry.path(), &dest);
        } else {
            std::fs::copy(entry.path(), dest).unwrap();
        }
    }
}

/// Change the web Deployment in 9.3.0's builds, which K0001 explains.
fn explained_change(s: &Setup) {
    s.out_for("9.3.0");
    for cluster in ["east", "west"] {
        s.manifest(
            "out-9.3.0",
            cluster,
            "Deployment",
            "web",
            "web",
            "image: web:2",
        );
    }
}

#[test]
fn dry_run_lists_the_steps_and_records_and_changes_nothing() {
    let s = Setup::new();
    // An error record that changes only a command cannot fail a build.
    s.releases(vec![serde_json::json!({
        "name": "drop-apply-alias",
        "kind": "error",
        "id": "K0003",
        "cli": ["kix apply"],
        "body": "`kix apply` is gone. Run `kix deploy`.",
    })]);
    let (code, out) = s.upgrade(&["--dry-run"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.starts_with("Kix 9.1.0 -> 9.3.0 (dry run, no files changed)\n"),
        "{out}"
    );
    assert!(
        out.contains("Release 9.2.1 predated structured release notes"),
        "{out}"
    );
    // A dry run builds nothing, so every change counts and none is marked.
    assert!(
        out.contains("`--dry-run` does not build clusters; `kix upgrade` marks notes for packages you use with `*`"),
        "{out}"
    );
    assert!(
        out.contains("    [K0001] web (9.2.0): `web` renames"),
        "{out}"
    );
    assert!(out.contains("    [K0002] echo-server (9.2.0)"), "{out}");
    assert!(
        out.contains("Check scripts and CI for `--old-flag`."),
        "{out}"
    );
    // A dry run cannot tell which error records stop the build, so it says
    // when they do and claims no stop.
    assert!(
        out.contains("  Config changes (the build fails if your clusters are affected):\n"),
        "{out}"
    );
    assert!(
        out.contains(
            "  Command changes (check scripts and CI):\n    [K0003] (9.3.0): `kix apply` is gone."
        ),
        "{out}"
    );
    assert!(
        out.contains("\nIf any config change above ([K0001], [K0002]) affects your clusters, `kix upgrade` will stop at each failing release so you can update your config.\n"),
        "{out}"
    );
    assert!(!out.contains("will stop for ["), "{out}");
    assert!(out.ends_with("Next: run `kix upgrade`.\n"), "{out}");
    // The steps are printed only with -v.
    assert!(!out.contains("Stepping plan"), "{out}");
    assert_eq!(s.pinned(), "9.1.0");
    assert!(!s.project.join("kix-upgrade.json").exists());
    assert!(s.installed().is_empty());
}

#[test]
fn dry_run_marks_nothing_and_asks_the_installed_kix_nothing() {
    let s = Setup::new();
    s.releases(vec![]);
    let bin = s.data.join("9.1.0/bin");
    std::fs::create_dir_all(&bin).unwrap();
    common::write_executable(&bin.join("kix"), FAKE.replace("__VERSION__", "9.1.0"));
    let (code, out) = s.upgrade(&["--dry-run"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.contains("2 changes between 9.1.0 and 9.3.0:\n  (`--dry-run` does not build clusters; `kix upgrade` marks notes for packages you use with `*`)\n"),
        "{out}"
    );
    assert!(out.contains("    [K0001] web (9.2.0):"), "{out}");
    assert!(out.contains("    [K0002] echo-server (9.2.0):"), "{out}");
    assert_eq!(s.calls(), "", "a dry run runs no Kix");
}

#[test]
fn nothing_to_upgrade_exits_0() {
    let s = Setup::new();
    s.releases(vec![]);
    s.pin_to("9.3.0");
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(
        out,
        "Already on the latest Kix release (9.3.0). Nothing to upgrade.\n"
    );
}

#[test]
fn a_jump_that_builds_pins_the_target_and_removes_nothing_it_keeps() {
    let s = Setup::new();
    s.releases(vec![]);
    explained_change(&s);
    let (code, out) = s.upgrade(&[]);
    // Any changed object needs a person.
    assert_eq!(code, 3, "{out}");
    assert_eq!(s.pinned(), "9.3.0");
    assert!(out.starts_with("Upgrading Kix 9.1.0 -> 9.3.0\n"), "{out}");
    assert!(
        out.contains("Building 2 clusters with current Kix 9.1.0 (east, west)... ok"),
        "{out}"
    );
    assert!(
        out.contains("Upgrading Kix 9.1.0 -> 9.3.0\nNote: Kix 9.2.1 has no release notes; see CHANGELOG.md.\n"),
        "{out}"
    );
    assert!(
        out.contains("  east, west:\n    ~ Deployment.apps/web@shop (web)\n"),
        "{out}"
    );
    assert!(
        out.ends_with("Upgraded to Kix 9.3.0, but review before deploying:\n  1. 2 objects changed in clusters east, west; read the changes above, or run\n     `kix plan <cluster>`, before you deploy.\n"),
        "{out}"
    );
    let calls = s.calls();
    assert!(calls.contains("9.1.0 export east"), "{calls}");
    assert!(calls.contains("9.3.0 export west"), "{calls}");
    assert!(!calls.contains("9.2.1"), "{calls}");
    assert_eq!(s.installed(), ["9.1.0", "9.3.0"]);
    let state = s.state();
    assert_eq!(
        state["schema"],
        format!("{}/upgrade/v1", kix::manifest::keys::DOMAIN)
    );
    assert_eq!(state["status"], "needs-person");
    assert_eq!(state["from"], "9.1.0");
    assert_eq!(state["to"], "9.3.0");
    assert_eq!(
        state["records"]["error"],
        serde_json::json!(["K0001", "K0002"])
    );
    assert!(state.get("unexplainedChanges").is_none());
    assert_eq!(state["sensitiveChanges"], 0);
}

#[test]
fn a_failed_jump_steps_and_stops_at_the_first_failing_minor_then_resumes() {
    let s = Setup::new();
    s.releases(vec![]);
    s.write("fake/fail-9.2.1", "");
    s.write("fake/fail-9.3.0", "");
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert!(
        out.contains("Building 2 clusters with Kix 9.3.0... failed (east, west)\nStepping one minor release at a time (9.2.1 -> 9.3.0):"),
        "{out}"
    );
    assert!(
        out.contains("  Cluster east:\n    error: [K0001] cluster east sets replicaCount, which Kix 9.2.1 renamed\n    Full build log: "),
        "{out}"
    );
    assert!(
        out.contains("  Config changes required in Kix 9.2.0:\n    * package used in this project\n  * [K0001] web:"),
        "{out}"
    );
    assert!(
        out.contains("Stopped at Kix 9.2.1 (step 1 of 2 toward 9.3.0)."),
        "{out}"
    );
    assert!(
        out.ends_with("Next: fix the error above, then run `kix upgrade` to continue to 9.3.0.\n"),
        "{out}"
    );
    assert_eq!(s.pinned(), "9.2.1");
    let state = s.state();
    assert_eq!(state["status"], "fix-needed");
    let steps: Vec<(String, String)> = state["steps"]
        .as_array()
        .unwrap()
        .iter()
        .map(|st| {
            (
                st["version"].as_str().unwrap().into(),
                st["result"].as_str().unwrap().into(),
            )
        })
        .collect();
    assert_eq!(
        steps,
        [
            ("9.3.0".to_string(), "failed".to_string()),
            ("9.2.1".to_string(), "failed".to_string())
        ]
    );
    // 9.3.0 was installed only to try the jump.
    assert_eq!(s.installed(), ["9.1.0", "9.2.1"]);

    // The user fixes the project for 9.2.1. The next run reuses the builds
    // from 9.1.0 and stops at 9.3.0.
    std::fs::remove_file(s.project.join("fake/fail-9.2.1")).unwrap();
    std::fs::remove_file(s.project.join("fake/calls.log")).unwrap();
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert!(
        out.starts_with(
            "Resuming upgrade Kix 9.1.0 -> 9.3.0 (from 9.2.1, reusing 9.1.0 baseline)\n"
        ),
        "{out}"
    );
    assert!(!s.calls().contains("9.1.0 export"), "{}", s.calls());
    assert_eq!(s.pinned(), "9.3.0");
    // A resume does not repeat the note about releases without notes.
    assert!(!out.contains("no release notes"), "{out}");
    // The failing step is the target, so there is nothing to continue to.
    assert!(
        out.contains("Stopped at Kix 9.3.0 (step 2 of 2).\nflake.nix and flake.lock are pinned to 9.3.0 so you can fix the build.\nNext: fix the error above, then run `kix upgrade` to finish the upgrade.\n"),
        "{out}"
    );

    std::fs::remove_file(s.project.join("fake/fail-9.3.0")).unwrap();
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(s.state()["status"], "done");
    assert_eq!(s.pinned(), "9.3.0");
}

#[test]
fn a_required_stop_ends_the_upgrade_at_that_minor() {
    let s = Setup::new();
    s.publish("9.1.0", "2026-01-01", None);
    s.publish(
        "9.2.0",
        "2026-02-01",
        Some(serde_json::json!([{
            "name": "move-records",
            "kind": "note",
            "state": true,
            "requiredStop": true,
            "body": "Kix moves its records.",
        }])),
    );
    s.publish("9.2.1", "2026-02-10", None);
    s.publish("9.3.0", "2026-03-01", None);
    let (code, report, out) = s.report(&[]);
    assert_eq!(code, 3, "{out}");
    assert_eq!(report["result"], "required_stop", "{report}");
    assert_eq!(report["reached"], "9.2.1");
    assert_eq!(report["target"], "9.3.0");
    assert!(
        out.ends_with("Next: commit this 9.2.1 step and deploy every cluster with `kix deploy <cluster>`, then run `kix upgrade` to continue to 9.3.0.\n"),
        "{out}"
    );
    assert_eq!(s.pinned(), "9.2.1");
    assert_eq!(s.state()["status"], "required-stop");
}

/// A program that runs an upgrade reads one document from stdout however the
/// upgrade ends, with the same exit code as the text form.
#[test]
fn the_json_report_says_how_an_upgrade_ended() {
    let s = Setup::new();
    s.releases(vec![serde_json::json!({
        "name": "move-data",
        "kind": "silent",
        "packages": ["db"],
        "touchesData": true,
        "body": "`db` keeps its data in a new volume.",
    })]);

    let (code, dry, _) = s.report(&["--dry-run"]);
    assert_eq!((code, &dry["result"]), (0, &serde_json::json!("dry_run")));
    assert_eq!(dry["target"], "9.3.0");
    assert_eq!(s.pinned(), "9.1.0");

    let (code, done, text) = s.report(&[]);
    assert_eq!(code, 3, "{text}");
    assert!(text.contains("Upgraded to Kix 9.3.0"), "{text}");
    assert_eq!(done["result"], "needs_review", "{done}");
    assert_eq!(done["input"], "kix");
    assert_eq!(done["clusters"], serde_json::json!(["east", "west"]));
    assert_eq!(done["from"], "9.1.0");
    assert_eq!(done["target"], "9.3.0");
    assert_eq!(done["reached"], "9.3.0");
    assert_eq!(done.get("failed"), None);
    let note = done["notes"]
        .as_array()
        .unwrap()
        .iter()
        .find(|n| n["reference"] == "move-data")
        .unwrap();
    assert_eq!(note["kind"], "silent");
    assert_eq!(note["touches_data"], true);
    assert_eq!(note["release"], "9.3.0");

    s.kix()
        .args(["upgrade", "--acknowledge", "move-data"])
        .assert()
        .success();
    let (code, again, _) = s.report(&[]);
    assert_eq!(code, 0);
    assert_eq!(again["result"], "nothing_to_do", "{again}");
}

/// The document of a failed upgrade names the version each cluster built
/// with last and the version that failed.
#[test]
fn the_json_report_of_a_failed_upgrade_names_what_failed() {
    let s = Setup::new();
    s.releases(vec![]);
    s.write("fake/fail-9.3.0-west", "");
    let (code, report, text) = s.report(&[]);
    assert_eq!(code, 1, "{text}");
    assert_eq!(report["result"], "build_failed", "{report}");
    assert_eq!(report["reached"], "9.2.1");
    assert_eq!(report["target"], "9.3.0");
    assert_eq!(report["failed"]["version"], "9.3.0");
    let clusters = report["failed"]["clusters"].as_array().unwrap();
    assert_eq!(clusters.len(), 1, "{report}");
    assert_eq!(clusters[0]["cluster"], "west");
    assert!(
        clusters[0]["error"].as_str().unwrap().contains("[K0001]"),
        "{report}"
    );

    // A run that goes on from there reports the clusters and the version
    // the first run started from.
    std::fs::remove_file(s.project.join("fake/fail-9.3.0-west")).unwrap();
    let (code, report, text) = s.report(&[]);
    assert_eq!(code, 0, "{text}");
    assert_eq!(report["result"], "upgraded", "{report}");
    assert_eq!(report["from"], "9.1.0");
    assert_eq!(report["reached"], "9.3.0");
    assert_eq!(report["clusters"], serde_json::json!(["east", "west"]));
    assert_eq!(report.get("failed"), None);

    // An upgrade that does not start prints the document too.
    let (code, report, text) = s.report(&["--to", "nonsense"]);
    assert_eq!(code, 1, "{text}");
    assert_eq!(report["result"], "error", "{report}");
    let message = report["message"].as_str().unwrap();
    assert!(message.contains("Invalid `--to` value"), "{message}");
    assert!(text.contains(message), "{text}");
}

#[test]
fn min_age_in_kix_toml_skips_new_releases() {
    let s = Setup::new();
    s.publish("9.1.0", "2026-01-01", None);
    s.publish("9.2.0", "2026-02-01", None);
    let today = chrono::Utc::now()
        .date_naive()
        .format("%Y-%m-%d")
        .to_string();
    s.publish("9.3.0", &today, None);
    let (_, out) = s.upgrade(&["--dry-run"]);
    assert!(out.starts_with("Kix 9.1.0 -> 9.3.0 (dry run"), "{out}");
    s.write("kix.toml", "[upgrade]\nmin-age = \"7d\"\n");
    let (_, out) = s.upgrade(&["--dry-run"]);
    assert!(out.starts_with("Kix 9.1.0 -> 9.2.0 (dry run"), "{out}");
    // The flag is gone: the delay is a project setting.
    let (code, out) = s.upgrade(&["--dry-run", "--min-age", "0d"]);
    assert_eq!(code, 1, "{out}");
    // A malformed value is refused.
    s.write("kix.toml", "[upgrade]\nmin-age = \"1w\"\n");
    let (code, out) = s.upgrade(&["--dry-run"]);
    assert_eq!(code, 1, "{out}");
}

#[test]
fn a_sensitive_change_needs_a_person() {
    let s = Setup::new();
    s.releases(vec![]);
    s.out_for("9.3.0");
    s.manifest(
        "out-9.3.0",
        "west",
        "ClusterRole",
        "db-reader",
        "db",
        "rules: [x]",
    );
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    assert!(out.contains("  east: no objects changed\n"), "{out}");
    assert!(
        out.contains("  west:\n    ~ ClusterRole.rbac.authorization.k8s.io/db-reader (db) [review: ClusterRole]\n"),
        "{out}"
    );
    assert!(
        out.contains("Upgraded to Kix 9.3.0, but review before deploying:\n  1. 1 ClusterRole changed in cluster west\n     (ClusterRole.rbac.authorization.k8s.io/db-reader).\n  2. 1 object changed in cluster west; read the changes above, or run `kix plan\n     west`, before you deploy.\n"),
        "{out}"
    );
    let state = s.state();
    assert_eq!(state["status"], "needs-person");
    assert_eq!(state["sensitiveChanges"], 1);
}

#[test]
fn lines_that_use_a_changed_flag_are_listed() {
    let s = Setup::new();
    s.releases(vec![]);
    s.write("ci/deploy.sh", "set -e\nkix deploy east --old-flag\n");
    s.write("CHANGELOG.md", "--old-flag\n");
    let git = |args: &[&str]| {
        let st = std::process::Command::new("git")
            .args(args)
            .current_dir(&s.project)
            .output()
            .unwrap();
        assert!(st.status.success(), "{st:?}");
    };
    git(&["init", "-q"]);
    git(&["add", "-A"]);
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.contains(
            "Project files matching changed commands or flags:\n  ci/deploy.sh:2: --old-flag"
        ),
        "{out}"
    );
    assert!(!out.contains("CHANGELOG.md:"), "{out}");
    assert_eq!(s.state()["cliHits"][0]["file"], "ci/deploy.sh");
}

#[test]
fn a_data_change_stops_deploys_until_acknowledged() {
    let s = Setup::new();
    s.releases(vec![serde_json::json!({
        "name": "move-data",
        "kind": "silent",
        "packages": ["db"],
        "touchesData": true,
        "body": "`db` keeps its data in a new volume.",
    })]);
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    assert!(out.contains("kix upgrade --acknowledge move-data"), "{out}");

    // Set as if selection chose this Kix, which it does in a real project.
    let chosen = |mut cmd: Command| {
        cmd.env("KIX_SELECTED_BY", "/usr/bin/kix");
        cmd
    };
    chosen(s.kix())
        .args(["deploy", "east"])
        .assert()
        .code(1)
        .stderr(predicate::str::starts_with(
            "Deploy blocked: upgrade to Kix 9.3.0 includes an unacknowledged data migration.",
        ))
        .stderr(predicate::str::contains(
            "  [move-data] (9.3.0, moves stored data):\n    `db` keeps its data in a new volume.",
        ))
        .stderr(predicate::str::contains(
            "  kix upgrade --acknowledge move-data\n",
        ));

    s.kix()
        .args(["upgrade", "--acknowledge", "nope"])
        .assert()
        .code(1)
        .stdout(predicate::str::contains("(pending: move-data)"));
    s.kix()
        .args(["upgrade", "--acknowledge", "move-data"])
        .assert()
        .success()
        .stdout("Acknowledged move-data in kix-upgrade.json. You can now run `kix deploy`.\n");
    assert_eq!(s.state()["acknowledged"], serde_json::json!(["move-data"]));

    // The deploy now goes past the check and starts to build, which stops
    // at once for want of a Kix runtime.
    let runtime = s.cache.join("empty-runtime");
    std::fs::create_dir_all(&runtime).unwrap();
    let out = chosen(s.kix())
        .env("KIX_RUNTIME_DIR", &runtime)
        .args(["deploy", "east"])
        .output()
        .unwrap();
    let all = format!(
        "{}{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(all.contains("Building cluster 'east'"), "{all}");
    assert!(!all.contains("move-data"), "{all}");
}

#[test]
fn a_prerelease_project_steps_through_its_own_release() {
    let s = Setup::new();
    s.releases(vec![]);
    s.pin_to("9.1.0-rc.1");
    let (code, out) = s.upgrade(&["--dry-run", "-v"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.starts_with("Kix 9.1.0-rc.1 -> 9.3.0 (dry run, no files changed)\n"),
        "{out}"
    );
    assert!(
        out.contains("Stepping plan if direct jump fails: 9.1.0, 9.2.1, 9.3.0 (3 versions would be installed)."),
        "{out}"
    );
}

/// Run `kix deploy east` as the Kix selection chose, with an empty Kix
/// runtime so that a deploy past the check stops as it starts to build,
/// and return its exit code and output.
fn deploy(s: &Setup) -> (i32, String) {
    let runtime = s.cache.join("empty-runtime");
    std::fs::create_dir_all(&runtime).unwrap();
    let out = s
        .kix()
        .env("KIX_SELECTED_BY", "/usr/bin/kix")
        .env("KIX_RUNTIME_DIR", &runtime)
        .args(["deploy", "east"])
        .output()
        .unwrap();
    (
        out.status.code().unwrap_or(-1),
        format!(
            "{}{}",
            String::from_utf8_lossy(&out.stdout),
            String::from_utf8_lossy(&out.stderr)
        ),
    )
}

fn data_record(name: &str, package: &str) -> serde_json::Value {
    serde_json::json!({
        "name": name,
        "kind": "silent",
        "packages": [package],
        "touchesData": true,
        "body": "Data moves.",
    })
}

#[test]
fn a_silent_record_applies_whatever_the_instance_is_called() {
    let s = Setup::new();
    // No instance is called `web`: the instance of package `web` is `frontend`.
    s.releases(vec![data_record("move-web-data", "web")]);
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    let state = s.state();
    assert_eq!(state["status"], "needs-person");
    assert_eq!(state["dataChanges"][0]["reference"], "move-web-data");
    let (code, out) = deploy(&s);
    assert_eq!(code, 1, "{out}");
    assert!(out.contains("move-web-data"), "{out}");
}

#[test]
fn a_data_record_for_a_package_no_cluster_installs_does_not_block_deploys() {
    let s = Setup::new();
    s.releases(vec![
        data_record("move-registry-data", "harbor"),
        data_record("move-db-data", "db"),
    ]);
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    // The release notes still list it, without the mark for a package in use.
    assert!(out.contains("[move-registry-data] harbor"), "{out}");
    let state = s.state();
    assert_eq!(
        state["dataChanges"]
            .as_array()
            .unwrap()
            .iter()
            .map(|d| d["reference"].as_str().unwrap())
            .collect::<Vec<_>>(),
        ["move-db-data"]
    );
    let (code, out) = s.upgrade(&["--acknowledge", "move-db-data"]);
    assert_eq!(code, 0, "{out}");
    let (_, out) = deploy(&s);
    assert!(out.contains("Building cluster 'east'"), "{out}");
}

/// Return the references of the data changes in the state of `s`.
fn data_changes(s: &Setup) -> Vec<String> {
    s.state()["dataChanges"]
        .as_array()
        .unwrap()
        .iter()
        .map(|d| d["reference"].as_str().unwrap().to_string())
        .collect()
}

#[test]
fn a_package_only_the_new_build_installs_counts() {
    let s = Setup::new();
    s.releases(vec![data_record("move-cache-data", "cache")]);
    s.out_for("9.3.0");
    s.instance("out-9.3.0", "east", "cache", Some("cache"));
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    assert!(out.contains("  * [move-cache-data] cache"), "{out}");
    assert_eq!(data_changes(&s), ["move-cache-data"]);
    assert_eq!(
        s.state()["packageIdsInUse"],
        serde_json::json!(["cache", "db", "web"])
    );
}

/// Install the experimental package `keycloak` in cluster `east`, and make
/// 9.3.0 graduate it: east fails to build on 9.3.0 until the project uses
/// the new name, and then its build installs `keycloak`.
fn graduate_keycloak(s: &Setup) {
    s.instance("out", "east", "sso", Some("experimental/keycloak"));
    s.out_for("9.3.0");
    s.instance("out-9.3.0", "east", "sso", Some("keycloak"));
    s.write("fake/fail-9.3.0-east", "");
}

#[test]
fn a_graduated_package_counts() {
    let s = Setup::new();
    s.releases(vec![data_record("move-keycloak-data", "keycloak")]);
    graduate_keycloak(&s);
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert!(out.contains("Stopped at Kix 9.3.0"), "{out}");
    assert_eq!(data_changes(&s), ["move-keycloak-data"]);

    // The person renames the package, and the resume finishes.
    std::fs::remove_file(s.project.join("fake/fail-9.3.0-east")).unwrap();
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    assert!(out.contains("  * [move-keycloak-data] keycloak"), "{out}");
    assert_eq!(data_changes(&s), ["move-keycloak-data"]);
    assert_eq!(
        s.state()["packageIdsInUse"],
        serde_json::json!(["db", "experimental/keycloak", "keycloak", "web"])
    );
}

#[test]
fn a_stopped_upgrade_blocks_deploys_for_every_data_record() {
    let s = Setup::new();
    s.releases(vec![
        data_record("move-keycloak-data", "keycloak"),
        data_record("move-registry-data", "harbor"),
    ]);
    // Only east would install `keycloak`, and east fails at that step, so
    // no complete build names the package yet.
    graduate_keycloak(&s);
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    let state = s.state();
    assert_eq!(state["status"], "fix-needed");
    assert!(state.get("packageIdsInUse").is_none(), "{state}");
    assert_eq!(
        data_changes(&s),
        ["move-keycloak-data", "move-registry-data"]
    );
    let (code, out) = deploy(&s);
    assert_eq!(code, 1, "{out}");
    assert!(out.contains("move-keycloak-data"), "{out}");
}

#[test]
fn a_resume_that_stops_before_it_builds_keeps_every_data_record() {
    let s = Setup::new();
    s.releases(vec![data_record("move-registry-data", "harbor")]);
    s.write("fake/fail-9.3.0", "");
    let system = kix::release::system().unwrap();
    let archive = s.site.join(format!("download/9.2.1/kix-{system}.tar.gz"));
    std::fs::rename(&archive, archive.with_extension("hidden")).unwrap();
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert_eq!(data_changes(&s), ["move-registry-data"]);
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert!(out.contains("Cannot download Kix 9.2.1"), "{out}");
    assert_eq!(data_changes(&s), ["move-registry-data"]);
}

#[test]
fn a_build_that_names_no_package_leaves_the_packages_unknown() {
    let s = Setup::new();
    s.releases(vec![data_record("move-registry-data", "harbor")]);
    // Kix 0.10.0-rc.4 and older write instances without an id.
    for cluster in ["east", "west"] {
        for name in ["frontend", "db", "site"] {
            s.instance("out", cluster, name, None);
        }
    }
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    let state = s.state();
    assert!(state.get("packageIdsInUse").is_none(), "{state}");
    assert_eq!(data_changes(&s), ["move-registry-data"]);
}

#[test]
fn an_acknowledgement_given_while_stopped_survives_the_finish() {
    let s = Setup::new();
    s.releases(vec![
        data_record("move-db-data", "db"),
        data_record("move-registry-data", "harbor"),
    ]);
    s.write("fake/fail-9.2.1", "");
    s.write("fake/fail-9.3.0", "");
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    let (code, out) = s.upgrade(&["--acknowledge", "move-db-data", "move-registry-data"]);
    assert_eq!(code, 0, "{out}");

    std::fs::remove_file(s.project.join("fake/fail-9.2.1")).unwrap();
    std::fs::remove_file(s.project.join("fake/fail-9.3.0")).unwrap();
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    assert!(!out.contains("--acknowledge"), "{out}");
    // `harbor` is not installed, so its change and acknowledgement go.
    assert_eq!(data_changes(&s), ["move-db-data"]);
    assert_eq!(
        s.state()["acknowledged"],
        serde_json::json!(["move-db-data"])
    );
    let (_, out) = deploy(&s);
    assert!(out.contains("Building cluster 'east'"), "{out}");
}

#[test]
fn a_resume_reads_the_packages_from_the_builds() {
    let s = Setup::new();
    s.releases(vec![
        data_record("move-cache-data", "cache"),
        data_record("move-registry-data", "harbor"),
    ]);
    s.write("fake/fail-9.2.1", "");
    s.write("fake/fail-9.3.0", "");
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert_eq!(s.state()["status"], "fix-needed");
    // Until the upgrade finishes, every data record counts.
    assert_eq!(data_changes(&s), ["move-cache-data", "move-registry-data"]);

    // A saved list is not read: the resume reads the cached baseline and
    // the new builds, in which 9.3.0 adds the package `cache`.
    let mut state = s.state();
    state["packageIdsInUse"] = serde_json::json!(["harbor"]);
    s.write("kix-upgrade.json", &state.to_string());
    std::fs::remove_file(s.project.join("fake/fail-9.2.1")).unwrap();
    std::fs::remove_file(s.project.join("fake/fail-9.3.0")).unwrap();
    std::fs::remove_file(s.project.join("fake/calls.log")).unwrap();
    s.out_for("9.3.0");
    s.instance("out-9.3.0", "west", "cache", Some("cache"));
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    assert!(!s.calls().contains("9.1.0 "), "{}", s.calls());
    assert_eq!(data_changes(&s), ["move-cache-data"]);
    assert_eq!(
        s.state()["packageIdsInUse"],
        serde_json::json!(["cache", "db", "web"])
    );
}

#[test]
fn an_upgrade_between_prereleases_lists_only_the_newer_records() {
    let s = Setup::new();
    s.publish("9.1.0", "2026-01-01", Some(serde_json::json!([])));
    // A prerelease ships every record since the last release, so rc.2
    // repeats rc.1's record.
    s.publish(
        "9.2.0-rc.1",
        "2026-01-02",
        Some(serde_json::json!([
            data_record("early", "db"),
            data_record("edited", "db")
        ])),
    );
    // A record edited after rc.1 says something new.
    let mut edited = data_record("edited", "db");
    edited["body"] = serde_json::json!("Data moves again; back up first.");
    s.publish(
        "9.2.0-rc.2",
        "2026-01-03",
        Some(serde_json::json!([
            data_record("early", "db"),
            edited,
            data_record("late", "db")
        ])),
    );
    s.pin_to("9.2.0-rc.1");
    let (code, out) = s.upgrade(&["--to", "9.2.0-rc.2"]);
    assert_eq!(code, 3, "{out}");
    assert!(!out.contains("[early]"), "{out}");
    assert!(out.contains("[late]"), "{out}");
    assert!(out.contains("[edited]"), "{out}");
    let state = s.state();
    let refs: Vec<&str> = state["dataChanges"]
        .as_array()
        .unwrap()
        .iter()
        .map(|d| d["reference"].as_str().unwrap())
        .collect();
    assert_eq!(refs, ["edited", "late"], "{state}");
}

#[test]
fn a_silent_record_without_data_needs_a_person_and_does_not_block_deploys() {
    let s = Setup::new();
    s.releases(vec![serde_json::json!({
        "name": "new-default",
        "kind": "silent",
        "packages": ["web"],
        "body": "A default changes.",
    })]);
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    let state = s.state();
    assert_eq!(state["status"], "needs-person");
    assert_eq!(
        state["records"]["silent"],
        serde_json::json!(["new-default"])
    );
    assert_eq!(state["dataChanges"], serde_json::json!([]));
    let (_, out) = deploy(&s);
    assert!(out.contains("Building cluster 'east'"), "{out}");
}

#[test]
fn a_second_upgrade_waits_for_acknowledged_data_changes() {
    let s = Setup::new();
    s.releases(vec![data_record("move-data", "db")]);
    let (code, _) = s.upgrade(&["--to", "9.2.1"]);
    // 9.2.1 carries no data change; the first upgrade stops at 9.2.1.
    assert_eq!(code, 0);
    s.upgrade(&[]);
    assert_eq!(s.pinned(), "9.3.0");
    let before = s.read("kix-upgrade.json");

    s.publish("9.4.0", "2026-04-01", Some(serde_json::json!([])));
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert!(out.contains("--acknowledge move-data"), "{out}");
    assert_eq!(s.read("kix-upgrade.json"), before);
    assert_eq!(s.pinned(), "9.3.0");

    s.kix()
        .args(["upgrade", "--acknowledge", "move-data"])
        .assert()
        .success();
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(s.pinned(), "9.4.0");
    // An acknowledgement belongs to the upgrade it was given for.
    assert_eq!(s.state()["acknowledged"], serde_json::json!([]));
}

#[test]
fn resuming_works_out_a_required_stop_again() {
    let s = Setup::new();
    s.publish("9.1.0", "2026-01-01", None);
    s.publish(
        "9.2.0",
        "2026-02-01",
        Some(serde_json::json!([{
            "name": "move-records",
            "kind": "note",
            "state": true,
            "requiredStop": true,
            "body": "Kix moves its records.",
        }])),
    );
    s.publish("9.2.1", "2026-02-10", None);
    s.publish("9.3.0", "2026-03-01", None);
    s.write("fake/fail-9.2.1", "");
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert_eq!(s.state()["status"], "fix-needed");
    assert_eq!(s.state()["to"], "9.2.1");

    std::fs::remove_file(s.project.join("fake/fail-9.2.1")).unwrap();
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    assert_eq!(s.state()["status"], "required-stop");
    assert_eq!(s.pinned(), "9.2.1");
}

#[test]
fn resuming_without_the_first_builds_is_refused() {
    let s = Setup::new();
    s.releases(vec![]);
    s.write("fake/fail-9.3.0", "");
    s.write("fake/fail-9.2.1", "");
    let (code, _) = s.upgrade(&[]);
    assert_eq!(code, 1);
    let before = std::path::PathBuf::from(s.state()["before"].as_str().unwrap());
    std::fs::remove_dir_all(&before).unwrap();
    std::fs::remove_file(s.project.join("fake/calls.log")).unwrap();
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert!(out.contains("kix-upgrade.json"), "{out}");
    assert_eq!(s.calls(), "", "Kix built nothing");
    assert_eq!(s.pinned(), "9.2.1");
}

#[test]
fn pruning_leaves_a_version_installed_before_the_run() {
    let s = Setup::new();
    s.releases(vec![]);
    let bin = s.data.join("9.2.1/bin");
    std::fs::create_dir_all(&bin).unwrap();
    common::write_executable(&bin.join("kix"), FAKE.replace("__VERSION__", "9.2.1"));
    s.write("fake/fail-9.3.0", "");
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert_eq!(s.pinned(), "9.3.0");
    assert_eq!(s.installed(), ["9.1.0", "9.2.1", "9.3.0"]);
}

#[test]
fn an_explained_sensitive_change_still_needs_a_person() {
    let s = Setup::new();
    s.releases(vec![serde_json::json!({
        "name": "db-reader-rules",
        "kind": "changed",
        "packages": ["db"],
        "body": "`db` reads more.",
    })]);
    s.out_for("9.3.0");
    for cluster in ["east", "west"] {
        s.manifest(
            "out-9.3.0",
            cluster,
            "ClusterRole",
            "db-reader",
            "db",
            "rules: [x]",
        );
    }
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    let state = s.state();
    assert_eq!(state["sensitiveChanges"], 2);
    assert_eq!(state["status"], "needs-person");
}

#[test]
fn a_plain_change_needs_a_person() {
    let s = Setup::new();
    s.releases(vec![]);
    s.out_for("9.3.0");
    s.manifest("out-9.3.0", "east", "ConfigMap", "extra", "web", "data: {}");
    s.manifest(
        "out-9.3.0",
        "east",
        "ConfigMap",
        "cache",
        "cache",
        "data: {}",
    );
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    let state = s.state();
    assert_eq!(state["status"], "needs-person");
    assert_eq!(state["sensitiveChanges"], 0);
    assert!(
        out.contains("  1. 2 objects changed in cluster east;"),
        "{out}"
    );
}

#[test]
fn an_interrupted_run_leaves_a_state_and_resumes() {
    let s = Setup::new();
    s.releases(vec![]);
    s.write("fake/fail-9.3.0", "");
    let system = kix::release::system().unwrap();
    let archive = s.site.join(format!("download/9.2.1/kix-{system}.tar.gz"));
    let hidden = archive.with_extension("hidden");
    std::fs::rename(&archive, &hidden).unwrap();
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert!(
        out.contains("Installing Kix 9.2.1... failed\n\nCannot download Kix 9.2.1: "),
        "{out}"
    );
    assert!(
        out.ends_with(
            "Next: check your network connection, then run `kix upgrade` to resume at Kix 9.2.1.\n"
        ),
        "{out}"
    );
    let state = s.state();
    assert_eq!(state["status"], "fix-needed");
    let last = state["steps"].as_array().unwrap().last().unwrap().clone();
    assert_eq!(last["version"], "9.2.1");
    assert_eq!(last["result"], "started");

    std::fs::rename(&hidden, &archive).unwrap();
    std::fs::remove_file(s.project.join("fake/fail-9.3.0")).unwrap();
    std::fs::remove_file(s.project.join("fake/calls.log")).unwrap();
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 0, "{out}");
    // The project is pinned to the target from the failed jump, so the
    // opening line names no step.
    assert!(
        out.starts_with("Resuming upgrade Kix 9.1.0 -> 9.3.0 (reusing 9.1.0 baseline)\n\n"),
        "{out}"
    );
    assert!(
        out.ends_with("Upgraded to Kix 9.3.0. Ready to deploy.\n"),
        "{out}"
    );
    assert!(!s.calls().contains("9.1.0 "), "{}", s.calls());
    assert!(s.calls().contains("9.2.1 export"), "{}", s.calls());
    assert_eq!(s.state()["status"], "done");
    assert_eq!(s.pinned(), "9.3.0");
}

/// Run `git` in `dir` with an identity and without signing.
fn git(dir: &Path, args: &[&str]) {
    let out = std::process::Command::new("git")
        .args([
            "-c",
            "user.name=test",
            "-c",
            "user.email=test@example.com",
            "-c",
            "commit.gpgSign=false",
            "-c",
            "tag.gpgSign=false",
        ])
        .args(args)
        .current_dir(dir)
        .output()
        .unwrap();
    assert!(out.status.success(), "git {args:?}: {out:?}");
}

/// The versions the test library repository has a tag for.
const LIBRARY_VERSIONS: &[&str] = &[
    "9.1.0-rc.1",
    "9.1.0",
    "9.2.0-rc.1",
    "9.2.0-rc.2",
    "9.2.0",
    "9.2.1",
    "9.3.0",
    "9.4.0",
];

/// Return a project flake.nix with `inputs` (name and url), whose Kix
/// library is the input `kix`, or else the first input.
fn project_flake(inputs: &[(&str, &str)]) -> String {
    let lines: String = inputs
        .iter()
        .map(|(name, url)| format!("  inputs.{name}.url = \"{url}\";\n"))
        .collect();
    let library = inputs
        .iter()
        .find(|(name, _)| *name == "kix")
        .unwrap_or(&inputs[0])
        .0;
    format!(
        r#"{{
{lines}  outputs = inputs: {{
    legacyPackages = builtins.listToAttrs (map (system: {{
      name = system;
      value.kixLibrary.version = inputs.{library}.version;
    }}) [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ]);
  }};
}}
"#
    )
}

/// Make a Kix library repository in `dir` with a tag `v<version>` for each
/// of `versions`, and return its flake url.
fn library_repo(dir: &Path, versions: &[&str]) -> String {
    std::fs::create_dir_all(dir).unwrap();
    git(dir, &["init", "-q", "-b", "main"]);
    std::fs::write(
        dir.join("flake.nix"),
        "{ outputs = _: { version = builtins.readFile ./VERSION; }; }\n",
    )
    .unwrap();
    for version in versions {
        std::fs::write(dir.join("VERSION"), version).unwrap();
        git(dir, &["add", "-A"]);
        git(dir, &["commit", "-q", "-m", version]);
        git(dir, &["tag", &format!("v{version}")]);
    }
    format!("git+file://{}", dir.display())
}

/// Lock the project's flake with the Nix in the Kix runtime.
fn lock_flake(dir: &Path) {
    let nix =
        kix::runtime::program_path(kix::runtime::Tool::Nix, kix::runtime::Want::Shipped).unwrap();
    let out = std::process::Command::new(nix)
        .args([
            "--extra-experimental-features",
            "nix-command flakes",
            "flake",
            "lock",
        ])
        .current_dir(dir)
        .output()
        .unwrap();
    assert!(out.status.success(), "nix flake lock: {out:?}");
}

/// Needs a Kix runtime (`KIX_RUNTIME_DIR` in the development shell), since
/// Kix reads the library input with Nix.
/// Needs a Kix runtime (`KIX_RUNTIME_DIR` in the development shell), since
/// Kix reads the library input with Nix.
#[test]
fn two_urls_kix_cannot_tell_apart_stop_for_an_edit_before_installing() {
    let s = Setup::new();
    s.releases(vec![]);
    let url = format!("{}?ref=refs/tags/v9.1.0", s.library);
    // The second url belongs to no input, so Kix cannot rule it out.
    let flake = project_flake(&[("kix", &url)]).replacen(
        "  outputs",
        &format!("  description = \"{url}\";\n  outputs"),
        1,
    );
    s.write("flake.nix", &flake);
    lock_flake(&s.project);
    let lock = s.read("flake.lock");
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 3, "{out}");
    assert!(
        out.contains(&format!(
            "Cannot update flake.nix automatically: two inputs use the Kix library's repository:\n  flake.nix:2:   inputs.kix.url = \"{url}\";\n  flake.nix:3:   description"
        )),
        "{out}"
    );
    assert!(
        out.contains("flake.nix and flake.lock were not changed. Upgrade state is saved in kix-upgrade.json (the 9.1.0 baseline build is cached)."),
        "{out}"
    );
    assert!(
        out.trim_end().ends_with("then run `kix upgrade` again."),
        "{out}"
    );
    assert_eq!(s.state()["status"], "edit-needed");
    assert_eq!(s.read("flake.nix"), flake);
    assert_eq!(s.read("flake.lock"), lock);
    assert_eq!(s.installed(), ["9.1.0"]);

    // After the person's edit, the rerun resumes from the version the
    // project is still on, locks the tag, and finishes.
    s.write("flake.nix", &flake.replacen("v9.1.0", "v9.3.0", 1));
    let (code, out) = s.upgrade(&[]);
    assert!(
        out.starts_with("Resuming upgrade Kix 9.1.0 -> 9.3.0 (reusing 9.1.0 baseline)\n"),
        "{out}"
    );
    assert!(
        out.contains("Pinned project to Kix 9.3.0 (updated flake.lock)"),
        "{out}"
    );
    assert_eq!(code, 0, "{out}");
    assert_eq!(s.pinned(), "9.3.0");
}

#[test]
fn a_project_that_does_not_build_now_is_left_alone() {
    let s = Setup::new();
    s.releases(vec![]);
    s.write("fake/fail-9.1.0", "");
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert!(
        out.contains("Building 2 clusters with current Kix 9.1.0 (east, west)... failed (2 of 2 failed: east, west)"),
        "{out}"
    );
    assert!(
        out.contains("Cannot start upgrade: clusters east, west do not build with your current Kix 9.1.0.\nNo project files were modified.\nNext: fix the build on Kix 9.1.0, then run `kix upgrade` again.\n"),
        "{out}"
    );
    assert_eq!(s.pinned(), "9.1.0");
    assert!(!s.project.join("kix-upgrade.json").exists());
}

#[test]
fn a_security_note_shows_its_cves_and_workaround() {
    let s = Setup::new();
    s.releases(vec![serde_json::json!({
        "name": "tls-fix",
        "kind": "security",
        "packages": ["web"],
        "cve": ["CVE-2026-0001"],
        "workaround": "Set `tls.minVersion` to 1.3.",
        "body": "`web` no longer accepts TLS 1.0.",
    })]);
    let (code, out) = s.upgrade(&["--dry-run"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.contains("  Security fixes (builds cleanly, recommended for this upgrade):\n    [tls-fix] web (9.3.0, CVE-2026-0001): `web` no longer accepts TLS 1.0.\n      Without upgrading: Set `tls.minVersion` to 1.3.\n"),
        "{out}"
    );
}

#[test]
fn a_range_without_listed_notes_says_so() {
    let s = Setup::new();
    s.publish("9.1.0", "2026-01-01", Some(serde_json::json!([])));
    s.publish(
        "9.2.0",
        "2026-02-01",
        Some(serde_json::json!([{"name": "a", "kind": "fixed", "body": "Fixed."}])),
    );
    let (code, out) = s.upgrade(&["--dry-run"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.contains("No breaking, security, or upgrade notes between 9.1.0 and 9.2.0.\n\n  1 minor feature or bugfix change"),
        "{out}"
    );
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.ends_with("Upgraded to Kix 9.2.0. Ready to deploy.\n"),
        "{out}"
    );
    assert_eq!(s.state()["status"], "done");
}

#[test]
fn the_kix_toml_delay_names_itself_when_nothing_is_old_enough() {
    let s = Setup::new();
    let today = chrono::Utc::now().date_naive();
    let day = |ago: i64| {
        (today - chrono::Duration::days(ago))
            .format("%Y-%m-%d")
            .to_string()
    };
    s.publish("9.1.0", &day(10), None);
    s.publish("9.2.0", &day(3), None);
    s.write("kix.toml", "[upgrade]\nmin-age = \"30d\"\n");
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert!(out.starts_with("No Kix release for "), "{out}");
    assert!(
        out.contains("is at least 30 days old (`min-age = \"30d\"` in kix.toml; newest release is 3 days old).\nNext: lower `min-age` in kix.toml"),
        "{out}"
    );
    s.write("kix.toml", "[upgrade]\nmin-age = \"7d\"\n");
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(
        out,
        "Already on Kix 9.1.0 (matches target 9.1.0 for `min-age = \"7d\"` in kix.toml). Nothing to upgrade.\n"
    );
}

#[test]
fn a_prerelease_named_in_full_is_a_target() {
    let s = Setup::new();
    s.publish("9.1.0", "2026-01-01", None);
    s.publish("9.2.0-rc.1", "2026-01-02", None);
    s.pin_to("9.1.0");
    let (code, out) = s.upgrade(&["--to", "9.2.0-rc.1"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.starts_with("Upgrading Kix 9.1.0 -> 9.2.0-rc.1\n"),
        "{out}"
    );
    assert_eq!(s.pinned(), "9.2.0-rc.1");

    // Without its full name, a prerelease is never chosen.
    let (code, out) = s.upgrade(&["--to", "9.2"]);
    assert_eq!(code, 1, "{out}");
}

#[test]
fn a_resumed_upgrade_keeps_its_prerelease_target() {
    let s = Setup::new();
    s.releases(vec![]);
    s.publish("9.2.0-rc.1", "2026-01-15", None);
    s.write("fake/fail-9.2.0-rc.1", "");
    let (code, out) = s.upgrade(&["--to", "9.2.0-rc.1"]);
    assert_eq!(code, 1, "{out}");
    assert_eq!(s.pinned(), "9.2.0-rc.1");
    assert!(
        out.contains("Next: fix the error above, then run `kix upgrade` to finish the upgrade."),
        "{out}"
    );

    // The rerun the message names finishes at the prerelease. It does not
    // go to the latest release, 9.3.0.
    std::fs::remove_file(s.project.join("fake/fail-9.2.0-rc.1")).unwrap();
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.starts_with("Resuming upgrade Kix 9.1.0 -> 9.2.0-rc.1 (reusing 9.1.0 baseline)\n"),
        "{out}"
    );
    assert_eq!(s.pinned(), "9.2.0-rc.1");
    assert_eq!(s.state()["status"], "done");
}

#[test]
fn a_resume_never_moves_the_project_below_its_pin() {
    let s = Setup::new();
    s.releases(vec![]);
    s.publish("9.2.0-rc.1", "2026-01-15", None);
    s.write("fake/fail-9.2.0-rc.1", "");
    let (code, out) = s.upgrade(&["--to", "9.2.0-rc.1"]);
    assert_eq!(code, 1, "{out}");
    let lock = s.read("flake.lock");

    // 9.1.0 is older than the 9.2.0-rc.1 the stopped run pinned.
    let (code, out) = s.upgrade(&["--to", "9.1"]);
    assert_eq!(code, 1, "{out}");
    assert!(
        out.contains("Cannot move this project to Kix 9.1.0: it is on Kix 9.2.0-rc.1"),
        "{out}"
    );
    assert_eq!(s.read("flake.lock"), lock);
}

#[test]
fn a_resume_of_a_state_without_its_request_asks_for_to() {
    let s = Setup::new();
    s.releases(vec![]);
    s.publish("9.2.0-rc.1", "2026-01-15", None);
    s.write("fake/fail-9.2.0-rc.1", "");
    let (code, out) = s.upgrade(&["--to", "9.2.0-rc.1"]);
    assert_eq!(code, 1, "{out}");
    let mut state = s.state();
    assert_eq!(state["requested"], "9.2.0-rc.1");

    // A Kix that did not record the request wrote this state. Aiming at the
    // latest release, 9.3.0, would leave the prerelease track unasked.
    state.as_object_mut().unwrap().remove("requested");
    s.write(
        "kix-upgrade.json",
        &serde_json::to_string_pretty(&state).unwrap(),
    );
    let lock = s.read("flake.lock");
    std::fs::remove_file(s.project.join("fake/fail-9.2.0-rc.1")).unwrap();
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert!(out.contains("kix upgrade --to <version>"), "{out}");
    assert_eq!(s.read("flake.lock"), lock);

    let (code, out) = s.upgrade(&["--to", "9.2.0-rc.1"]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(s.pinned(), "9.2.0-rc.1");
}

#[test]
fn an_upgrade_to_the_latest_release_records_that_it_asked_for_it() {
    let s = Setup::new();
    s.releases(vec![]);
    s.write("fake/fail-9.3.0", "");
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert_eq!(s.state()["requested"], "latest");
}

#[test]
fn the_version_the_project_is_on_needs_no_release_index() {
    let s = Setup::new();
    // No release site: Kix must not read the index.
    let lock = s.read("flake.lock");
    let (code, out) = s.upgrade(&["--to", "9.1.0"]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(out, "Already on Kix 9.1.0. Nothing to upgrade.\n");
    assert_eq!(s.read("flake.lock"), lock);
    assert!(!s.project.join("kix-upgrade.json").exists());
}

#[test]
fn an_older_target_is_refused_and_changes_nothing() {
    let s = Setup::new();
    s.pin_to("9.2.1");
    let lock = s.read("flake.lock");
    let flake = s.read("flake.nix");
    let refused = "Cannot move this project to Kix 9.1.0: it is on Kix 9.2.1, and `kix upgrade` only moves a project to a newer version.\nNo project files were modified.\nNext: to go back to Kix 9.1.0, restore flake.nix and flake.lock from a commit that pinned it.\n";

    // An exact version needs no release index.
    for args in [&["--to", "9.1.0"][..], &["--to", "9.1.0", "--dry-run"]] {
        let (code, out) = s.upgrade(args);
        assert_eq!(code, 1, "{out}");
        assert_eq!(out, refused);
    }
    // A minor series resolves to an older release.
    s.releases(vec![]);
    let (code, out) = s.upgrade(&["--to", "9.1"]);
    assert_eq!(code, 1, "{out}");
    assert_eq!(out, refused);

    // A tag moved back by hand stays as the person wrote it.
    let moved = flake.replace("v9.2.1", "v9.1.0");
    s.write("flake.nix", &moved);
    let (code, out) = s.upgrade(&["--to", "9.1.0"]);
    assert_eq!(code, 1, "{out}");
    assert_eq!(out, refused);
    assert_eq!(s.read("flake.nix"), moved);
    assert_eq!(s.read("flake.lock"), lock);
    assert!(!s.project.join("kix-upgrade.json").exists());
}

#[test]
fn a_tag_moved_by_hand_upgrades_from_the_locked_version() {
    let s = Setup::new();
    s.releases(vec![]);
    explained_change(&s);
    let lock = s.read("flake.lock");
    let moved = s.read("flake.nix").replace("v9.1.0", "v9.3.0");
    s.write("flake.nix", &moved);

    // A dry run changes nothing.
    let (code, out) = s.upgrade(&["--dry-run"]);
    assert_eq!(code, 0, "{out}");
    assert!(out.starts_with("Kix 9.1.0 -> 9.3.0 (dry run"), "{out}");
    assert_eq!(s.read("flake.nix"), moved);
    assert_eq!(s.read("flake.lock"), lock);

    let (code, out) = s.upgrade(&["--to", "9.3.0"]);
    assert_eq!(code, 3, "{out}");
    assert!(
        out.starts_with("flake.nix asked for Kix 9.3.0, but flake.lock pins Kix 9.1.0. Kix set flake.nix back to 9.1.0 to upgrade from there.\nUpgrading Kix 9.1.0 -> 9.3.0\n"),
        "{out}"
    );
    let calls = s.calls();
    assert!(calls.contains("9.1.0 export east"), "{calls}");
    assert!(calls.contains("9.3.0 export east"), "{calls}");
    assert!(out.contains("~ Deployment.apps/web@shop (web)"), "{out}");
    assert_eq!(s.pinned(), "9.3.0");
    assert_eq!(s.read("flake.nix"), moved);
}

#[test]
fn a_project_that_pins_no_version_is_pinned_without_builds() {
    let s = Setup::new();
    // A local repository with no ref follows its checkout.
    s.flake(&s.library);
    let (code, out) = s.upgrade(&["--to", "9.3.0"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.starts_with("Pinned the Kix library to 9.3.0 (updated flake.nix, flake.lock)."),
        "{out}"
    );
    assert!(out.ends_with("Commit flake.nix and flake.lock.\n"), "{out}");
    assert_eq!(s.pinned(), "9.3.0");
    assert!(
        s.read("flake.nix")
            .contains(&format!("{}?ref=refs/tags/v9.3.0", s.library)),
        "{}",
        s.read("flake.nix")
    );
    assert_eq!(s.calls(), "", "Kix built nothing");

    // Without a flake.lock, Kix creates it.
    std::fs::remove_file(s.project.join("flake.lock")).unwrap();
    let (code, out) = s.upgrade(&["--to", "9.2.1"]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(s.pinned(), "9.2.1");
}

#[test]
fn pinning_lists_kix_toml_when_the_kix_line_was_deleted() {
    let s = Setup::new();
    s.flake(&s.library);
    s.write("kix.toml", "kix = \"9.1\"\n");
    git(&s.project, &["init", "-q"]);
    git(&s.project, &["add", "-A"]);
    git(&s.project, &["commit", "-q", "-m", "0.9"]);
    s.write("kix.toml", "");
    let (code, out) = s.upgrade(&["--to", "9.3.0"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.ends_with("Commit flake.nix, flake.lock, and kix.toml.\n"),
        "{out}"
    );
}

/// A project on Kix 9.1.0 whose `[versions]` table puts `east` on the input
/// `kix` and `west` on the input `kix-stable`.
fn two_versions(s: &Setup) {
    let url = format!("{}?ref=refs/tags/v9.1.0", s.library);
    s.write(
        "flake.nix",
        &project_flake(&[("kix", &url), ("kix-stable", &url)]),
    );
    lock_flake(&s.project);
    s.write(
        "kix.toml",
        "[versions]\nkix = [\"east\"]\nkix-stable = [\"west\"]\n",
    );
}

/// Return the release tag `flake.lock` records for the input `input`.
fn locked_tag(s: &Setup, input: &str) -> String {
    let lock: serde_json::Value = serde_json::from_str(&s.read("flake.lock")).unwrap();
    let node = lock["nodes"]["root"]["inputs"][input].as_str().unwrap();
    lock["nodes"][node]["original"]["ref"]
        .as_str()
        .unwrap()
        .to_string()
}

#[test]
fn an_upgrade_moves_only_the_input_kix_and_builds_only_its_clusters() {
    let s = Setup::new();
    s.releases(vec![]);
    two_versions(&s);
    let (code, out) = s.upgrade(&["--to", "9.2.0"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.contains("Input `kix` in flake.nix, used by east"),
        "{out}"
    );
    assert_eq!(locked_tag(&s, "kix"), "refs/tags/v9.2.0");
    assert_eq!(locked_tag(&s, "kix-stable"), "refs/tags/v9.1.0");
    let calls = s.calls();
    assert!(calls.contains("export east"), "{calls}");
    assert!(!calls.contains("west"), "{calls}");
    assert!(!calls.contains("list clusters"), "{calls}");
    assert_eq!(s.state()["clusters"], serde_json::json!(["east"]));
}

#[test]
fn a_named_input_moves_to_the_version_kix_is_on() {
    let s = Setup::new();
    s.releases(vec![]);
    two_versions(&s);
    let (code, out) = s.upgrade(&["--to", "9.2.0"]);
    assert_eq!(code, 0, "{out}");

    let (code, out) = s.upgrade(&["kix-stable"]);
    assert_eq!(code, 0, "{out}");
    assert!(out.starts_with("Upgrading Kix 9.1.0 -> 9.2.0\n"), "{out}");
    assert!(
        out.contains("Input `kix-stable` in flake.nix, used by west"),
        "{out}"
    );
    assert!(
        out.contains("Pinned input `kix-stable` to Kix 9.2.0 (updated flake.nix, flake.lock)"),
        "{out}"
    );
    assert!(
        out.ends_with("Upgraded input `kix-stable` to Kix 9.2.0. Ready to deploy.\n"),
        "{out}"
    );
    assert_eq!(locked_tag(&s, "kix"), "refs/tags/v9.2.0");
    assert_eq!(locked_tag(&s, "kix-stable"), "refs/tags/v9.2.0");
    assert_eq!(s.state()["input"], "kix-stable");
    assert_eq!(s.state()["clusters"], serde_json::json!(["west"]));

    let (code, out) = s.upgrade(&["kix-stable"]);
    assert_eq!(code, 0, "{out}");
    assert!(out.contains("Already on Kix 9.2.0"), "{out}");
}

/// One cluster tries a newer version while `kix`, the project's default, and
/// every other cluster stay where they are.
#[test]
fn an_input_may_pin_a_newer_version_than_kix() {
    let s = Setup::new();
    s.releases(vec![]);
    two_versions(&s);
    let (code, out) = s.upgrade(&["kix-stable", "--to", "9.3.0"]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(locked_tag(&s, "kix"), "refs/tags/v9.1.0");
    assert_eq!(locked_tag(&s, "kix-stable"), "refs/tags/v9.3.0");
    assert_eq!(s.state()["clusters"], serde_json::json!(["west"]));

    // Without `--to`, the input would go back to the version of `kix`.
    let (code, out) = s.upgrade(&["kix-stable"]);
    assert_eq!(code, 1, "{out}");
    assert!(
        out.contains("`kix-stable` pins Kix 9.3.0, which is newer than Kix 9.1.0 on input `kix`.\nNo project files were modified.\nNext: pass a version with `kix upgrade kix-stable --to <version>`."),
        "{out}"
    );

    // Moving the cluster back is an edit, because `kix upgrade` moves to
    // newer versions only.
    let (code, out) = s.upgrade(&["west", "--to", "kix"]);
    assert_eq!(code, 1, "{out}");
    assert!(
        out.contains("Next: to go back to Kix 9.1.0, move `\"west\"` from `kix-stable` to `kix` in kix.toml [versions] yourself."),
        "{out}"
    );
    assert!(!out.contains("kix upgrade kix`"), "{out}");
}

#[test]
fn a_cluster_moves_to_another_input_after_a_review() {
    let s = Setup::new();
    s.releases(vec![]);
    two_versions(&s);
    let (code, out) = s.upgrade(&["--to", "9.2.0"]);
    assert_eq!(code, 0, "{out}");
    s.out_for("9.2.0");
    s.manifest(
        "out-9.2.0",
        "west",
        "Deployment",
        "web",
        "web",
        "image: web:2",
    );

    let (code, out) = s.upgrade(&["west", "--dry-run"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.contains("Next: run `kix upgrade west --to kix`."),
        "{out}"
    );
    assert!(s.read("kix.toml").contains("kix-stable = [\"west\"]"));

    let (code, out) = s.upgrade(&["west", "--to", "kix"]);
    assert_eq!(code, 3, "{out}");
    assert!(
        out.contains("Cluster `west`, from input `kix-stable` to input `kix`"),
        "{out}"
    );
    assert!(
        out.contains("Moved cluster `west` to input `kix` on Kix 9.2.0 (updated kix.toml)"),
        "{out}"
    );
    assert!(
        out.contains(
            "Moved cluster `west` to Kix 9.2.0 (input `kix`), but review before deploying:"
        ),
        "{out}"
    );
    assert_eq!(
        s.read("kix.toml"),
        "[versions]\nkix = [\"east\", \"west\"]\nkix-stable = []\n"
    );
    // The lock holds the versions, and a move changes none.
    assert_eq!(locked_tag(&s, "kix-stable"), "refs/tags/v9.1.0");
    assert_eq!(s.state()["cluster"], "west");

    let (code, out) = s.upgrade(&["west"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.contains("Cluster `west` already uses input `kix`. Nothing to move."),
        "{out}"
    );
}

#[test]
fn a_cluster_that_fails_on_its_new_input_stays_there_and_resumes() {
    let s = Setup::new();
    s.releases(vec![]);
    two_versions(&s);
    let (code, out) = s.upgrade(&["--to", "9.2.0"]);
    assert_eq!(code, 0, "{out}");
    s.write("fake/fail-9.2.0", "");
    let (code, out) = s.upgrade(&["west"]);
    assert_eq!(code, 1, "{out}");
    assert!(
        out.contains("kix.toml now lists cluster `west` under `kix` (Kix 9.2.0) so you can fix the build.\nNext: fix the error above, then run `kix upgrade west --to kix` to finish the upgrade."),
        "{out}"
    );
    // Another upgrade waits for this one.
    let (code, out) = s.upgrade(&[]);
    assert_eq!(code, 1, "{out}");
    assert!(
        out.contains("Next: run `kix upgrade west --to kix` to finish that upgrade, or delete kix-upgrade.json to discard its saved state."),
        "{out}"
    );
    std::fs::remove_file(s.project.join("fake/fail-9.2.0")).unwrap();
    let (code, out) = s.upgrade(&["west"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.starts_with("Resuming upgrade Kix 9.1.0 -> 9.2.0 (reusing 9.1.0 baseline)\n"),
        "{out}"
    );
}

#[test]
fn a_new_input_is_locked_by_upgrading_it() {
    let s = Setup::new();
    s.releases(vec![]);
    let url = format!("{}?ref=refs/tags/v9.1.0", s.library);
    s.write(
        "flake.nix",
        &project_flake(&[("kix", &url), ("kix-stable", &url)]),
    );
    s.write(
        "kix.toml",
        "[versions]\nkix = [\"east\"]\nkix-stable = [\"west\"]\n",
    );
    // flake.lock holds only `kix`, as it did before the second input.
    let out = s.kix().args(["build", "west"]).output().unwrap();
    let err = String::from_utf8_lossy(&out.stderr);
    assert!(
        err.contains("Input `kix-stable` is defined in flake.nix and kix.toml [versions], but is not locked in flake.lock yet. Run `kix upgrade kix-stable` to lock it."),
        "{err}"
    );
    let (code, out) = s.upgrade(&["kix-stable"]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(locked_tag(&s, "kix-stable"), "refs/tags/v9.1.0");
}

#[test]
fn the_first_lock_of_an_input_keeps_the_tag_flake_nix_names() {
    let s = Setup::new();
    s.releases(vec![]);
    let url = |version: &str| format!("{}?ref=refs/tags/v{version}", s.library);
    s.write("flake.nix", &project_flake(&[("kix", &url("9.1.0"))]));
    let (code, out) = s.upgrade(&["--to", "9.2.0"]);
    assert_eq!(code, 0, "{out}");
    let flake = project_flake(&[("kix", &url("9.2.0")), ("kix-stable", &url("9.1.0"))]);
    s.write("flake.nix", &flake);
    s.write(
        "kix.toml",
        "[versions]\nkix = [\"east\"]\nkix-stable = [\"west\"]\n",
    );
    std::fs::remove_file(s.project.join("kix-upgrade.json")).ok();

    let (code, out) = s.upgrade(&["kix-stable", "--dry-run"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.contains("would pin input `kix-stable` to Kix 9.1.0"),
        "{out}"
    );
    let (code, out) = s.upgrade(&["kix-stable"]);
    assert_eq!(code, 0, "{out}");
    assert!(
        out.contains("Pinned input `kix-stable` to Kix 9.1.0 (updated flake.lock)"),
        "{out}"
    );
    assert_eq!(s.read("flake.nix"), flake);
    assert_eq!(locked_tag(&s, "kix-stable"), "refs/tags/v9.1.0");

    // Once the input is locked, the command moves it to the version of `kix`.
    let (code, out) = s.upgrade(&["kix-stable"]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(locked_tag(&s, "kix-stable"), "refs/tags/v9.2.0");
}

#[test]
fn a_name_that_is_no_input_and_no_cluster_is_refused() {
    let s = Setup::new();
    s.releases(vec![]);
    let (code, out) = s.upgrade(&["west"]);
    assert_eq!(code, 1, "{out}");
    assert!(
        out.contains("kix.toml has no [versions] table, so every cluster in this project uses the same version of Kix"),
        "{out}"
    );
    two_versions(&s);
    let (code, out) = s.upgrade(&["north"]);
    assert_eq!(code, 1, "{out}");
    assert!(
        out.contains("`north` is neither an input nor a cluster in kix.toml [versions] (inputs: `kix`, `kix-stable`)"),
        "{out}"
    );
}

/// How a pin compares with the image the instance uses without its pins.
type Stands = (
    &'static str,
    &'static str,
    &'static str,
    Option<&'static str>,
);

/// Let Kix `version` list the pinned images of `cluster`: for each, the
/// instance, the option, the tag without the pins, and how the pin compares
/// with it. The pins come from `pins.json`.
fn stands(s: &Setup, version: &str, cluster: &str, images: &[Stands]) {
    let file: serde_json::Value = serde_json::from_str(&s.read("pins.json")).unwrap();
    let images: Vec<serde_json::Value> = images
        .iter()
        .map(|(instance, option, unpinned, compared)| {
            let (namespace, name) = instance.split_once('/').unwrap();
            let pin = &file["instances"][instance][option];
            serde_json::json!({
                "namespace": namespace, "instance": name, "option": option,
                "repository": pin["repository"], "tag": pin["tag"], "digest": null,
                "origin": "pin", "pin": {"map": "instances", "key": instance},
                "dependency": null, "file": "pins.json", "line": null,
                "default": {
                    "repository": pin["repository"], "tag": unpinned, "digest": null,
                },
                "comparedToDefault": compared,
            })
        })
        .collect();
    let doc = serde_json::json!({
        "version": 1, "cluster": cluster, "pinsFile": "pins.json",
        "pinsFileUnknown": null, "images": images,
    });
    s.write(
        &format!("fake/options-{version}-{cluster}.json"),
        &doc.to_string(),
    );
}

/// Write `pins.json` with a pin for each `(instance, option, tag, extra)`,
/// where `extra` holds more fields of the pin.
fn pins(s: &Setup, pins: &[(&str, &str, &str, serde_json::Value)]) {
    let mut instances = serde_json::json!({});
    for (instance, option, tag, extra) in pins {
        let mut pin = serde_json::json!({"repository": "reg.example/app", "tag": tag});
        pin.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        instances[instance][option] = pin;
    }
    let doc = serde_json::json!({
        "version": 3, "managedBy": "kix pin", "images": {}, "instances": instances,
    });
    s.write("pins.json", &doc.to_string());
}

/// Return the pins `pins.json` holds, as `<instance> <option>`.
fn pins_left(s: &Setup) -> Vec<String> {
    let file: serde_json::Value = serde_json::from_str(&s.read("pins.json")).unwrap();
    file["instances"]
        .as_object()
        .into_iter()
        .flatten()
        .flat_map(|(instance, options)| {
            options
                .as_object()
                .unwrap()
                .keys()
                .map(move |option| format!("{instance} {option}"))
        })
        .collect()
}

const NEWER: Option<&str> = Some("newer");
const SAME: Option<&str> = Some("same");
const OLDER: Option<&str> = Some("older");

/// Every way a pin can stand before and after an upgrade, except the ones
/// that stop it. `west` has no pins.
#[test]
fn an_upgrade_removes_the_pins_kix_has_caught_up_with() {
    let s = Setup::new();
    s.releases(vec![]);
    let none = || serde_json::json!({});
    pins(
        &s,
        &[
            (
                "a/older",
                "image",
                "2.0.1",
                serde_json::json!({"note": "For the CVE fix."}),
            ),
            ("a/same", "image", "2.0.1", none()),
            (
                "a/held",
                "image",
                "2.0.1",
                serde_json::json!({"holdBack": "2.1 is slow."}),
            ),
            ("a/ahead", "image", "2.0.1", none()),
            ("a/always-same", "image", "2.0.1", none()),
            ("a/moving", "image", "main", none()),
            // Both images of `both` caught up. One of `half` did not.
            ("a/both", "image", "2.0.1", none()),
            ("a/both", "sidecar.image", "1.1.1", none()),
            ("a/half", "image", "2.0.1", none()),
            ("a/half", "sidecar.image", "1.1.1", none()),
        ],
    );
    let list = |version, rows: [(&'static str, Option<&'static str>); 10]| {
        let names = [
            ("a/older", "image"),
            ("a/same", "image"),
            ("a/held", "image"),
            ("a/ahead", "image"),
            ("a/always-same", "image"),
            ("a/moving", "image"),
            ("a/both", "image"),
            ("a/both", "sidecar.image"),
            ("a/half", "image"),
            ("a/half", "sidecar.image"),
        ];
        let images: Vec<Stands> = names
            .iter()
            .zip(rows)
            .map(|((instance, option), (unpinned, compared))| {
                (*instance, *option, unpinned, compared)
            })
            .collect();
        stands(&s, version, "east", &images);
        stands(&s, version, "west", &[]);
    };
    list(
        "9.1.0",
        [
            ("2.0.0", NEWER),
            ("2.0.0", NEWER),
            ("2.0.0", NEWER),
            ("2.0.0", NEWER),
            ("2.0.1", SAME),
            ("2.0.0", None),
            ("2.0.0", NEWER),
            ("1.1.0", NEWER),
            ("2.0.0", NEWER),
            ("1.1.0", NEWER),
        ],
    );
    list(
        "9.3.0",
        [
            ("2.1.0", OLDER),
            ("2.0.1", SAME),
            ("2.1.0", OLDER),
            ("2.0.0", NEWER),
            ("2.0.1", SAME),
            ("2.1.0", None),
            ("2.1.0", OLDER),
            ("1.1.1", SAME),
            ("2.0.1", SAME),
            ("1.1.0", NEWER),
        ],
    );
    let (code, report, out) = s.report(&[]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(
        pins_left(&s),
        [
            "a/ahead image",
            "a/always-same image",
            "a/half image",
            "a/half sidecar.image",
            "a/held image",
            "a/moving image",
        ]
    );
    assert!(
        out.contains(
            "Removed pins from pins.json, because Kix 9.3.0 has caught up with them:
  a/both image: 2.0.1 -> 2.1.0
  a/both sidecar.image: 1.1.1 (the same version)
  a/older image: 2.0.1 -> 2.1.0
    Its note was: For the CVE fix.
  a/same image: 2.0.1 (the same version)
Left pins in pins.json, although Kix 9.3.0 has caught up with them:
  a/half image: 2.0.1 (the same version)
    Kix has not caught up with sidecar.image of this instance, and removes its pins together.
  a/held image: 2.0.1 (2.1.0 without pins)
    Reason: 2.1 is slow.
"
        ),
        "{out}"
    );
    let reported: Vec<(&str, &str)> = report["pins"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| {
            (
                p["instance"].as_str().unwrap(),
                p["result"].as_str().unwrap(),
            )
        })
        .collect();
    assert_eq!(
        reported,
        [
            ("a/both", "removed"),
            ("a/both", "removed"),
            ("a/half", "waiting"),
            ("a/held", "held"),
            ("a/older", "removed"),
            ("a/same", "removed"),
        ]
    );
    assert_eq!(report["pins"][4]["pin"]["note"], "For the CVE fix.");
    assert_eq!(report["pins"][4]["without_pins"]["tag"], "2.1.0");
    assert_eq!(report["pins"][4]["clusters"], serde_json::json!(["east"]));
}

/// Kix 9.1.0 cannot list image options here, like a Kix from before the
/// command. The upgrade then removes nothing, and names every pin that needs
/// a decision before it builds anything. It takes no smaller steps.
#[test]
fn an_older_pin_without_a_reason_stops_before_the_build_and_resumes() {
    let s = Setup::new();
    s.releases(vec![]);
    let none = || serde_json::json!({});
    pins(
        &s,
        &[
            ("a/one", "image", "2.0.1", none()),
            ("a/two", "sidecar.image", "1.1", none()),
            ("a/same", "image", "2.1.0", none()),
        ],
    );
    let list = |cluster: &str| {
        stands(
            &s,
            "9.3.0",
            cluster,
            &[
                ("a/one", "image", "2.1.0", OLDER),
                ("a/two", "sidecar.image", "1.2", OLDER),
                ("a/same", "image", "2.1.0", SAME),
            ],
        );
    };
    list("east");
    let before = s.read("pins.json");
    let (code, report, out) = s.report(&[]);
    assert_eq!(code, 3, "{out}");
    assert!(
        out.ends_with(
            "Upgrade stopped at Kix 9.3.0, before the build: 2 pins hold an app back and give no reason.

  pins.json, used by east:
    a/one image: 2.0.1 (2.1.0 without pins)
      To use 2.1.0:      kix pin rm a/one
      To stay on 2.0.1:  kix pin set a/one --hold-back \"<reason>\"
    a/two sidecar.image: 1.1 (1.2 without pins)
      To use 1.2:      kix pin rm a/two --option sidecar.image
      To stay on 1.1:  kix pin set a/two --option sidecar.image --hold-back \"<reason>\"

Next: decide for each pin, then run `kix upgrade` again.
"
        ),
        "{out}"
    );
    assert_eq!(report["result"], "edit_needed", "{report}");
    assert_eq!(report["pins"].as_array().unwrap().len(), 2, "{report}");
    assert_eq!(report["pins"][0]["result"], "needs_reason");
    assert_eq!(s.pinned(), "9.3.0");
    assert_eq!(s.read("pins.json"), before);
    let calls = s.calls();
    assert!(!calls.contains("9.3.0 export"), "{calls}");
    assert!(!calls.contains("9.2.1"), "{calls}");

    // One pin removed, and a reason for the other.
    let held = serde_json::json!({"holdBack": "2.1 is slow."});
    pins(
        &s,
        &[
            ("a/one", "image", "2.0.1", held),
            ("a/same", "image", "2.1.0", none()),
        ],
    );
    let (code, report, out) = s.report(&[]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(report["pins"], serde_json::json!([]), "{report}");
    assert_eq!(pins_left(&s), ["a/one image", "a/same image"]);
    assert!(!out.contains("pins.json"), "{out}");
}

/// The pin is newer than the package of 9.2.1 and older than the one of
/// 9.3.0, so it must be back in the file when the upgrade stops at 9.2.1.
#[test]
fn a_failed_jump_puts_the_removed_pins_back() {
    let s = Setup::new();
    s.releases(vec![]);
    pins(&s, &[("a/one", "image", "2.0.1", serde_json::json!({}))]);
    for (version, unpinned, compared) in [
        ("9.1.0", "2.0.0", NEWER),
        ("9.2.1", "2.0.0", NEWER),
        ("9.3.0", "2.1.0", OLDER),
    ] {
        stands(
            &s,
            version,
            "east",
            &[("a/one", "image", unpinned, compared)],
        );
    }
    s.write("fake/fail-9.2.1", "");
    s.write("fake/fail-9.3.0", "");
    let before = s.read("pins.json");
    let (code, report, out) = s.report(&[]);
    assert_eq!(code, 1, "{out}");
    assert_eq!(s.pinned(), "9.2.1");
    assert_eq!(s.read("pins.json"), before);
    assert_eq!(report["pins"], serde_json::json!([]), "{report}");
    assert!(
        out.contains("Put the removed pins back in pins.json.\nStepping one minor release"),
        "{out}"
    );

    // The next run steps on to 9.3.0, and removes the pin there. The pin
    // stays removed when that build fails.
    std::fs::remove_file(s.project.join("fake/fail-9.2.1")).unwrap();
    let (code, report, out) = s.report(&[]);
    assert_eq!(code, 1, "{out}");
    assert_eq!(s.pinned(), "9.3.0");
    assert!(pins_left(&s).is_empty(), "{}", s.read("pins.json"));
    assert_eq!(report["pins"][0]["result"], "removed", "{report}");
}

/// A pin stays while one of the clusters that share the file still needs it.
#[test]
fn a_pin_another_cluster_of_the_upgrade_needs_stays() {
    let s = Setup::new();
    s.releases(vec![]);
    pins(&s, &[("a/one", "image", "2.0.1", serde_json::json!({}))]);
    for (cluster, unpinned, compared) in [("east", "2.0.1", SAME), ("west", "2.0.0", NEWER)] {
        stands(&s, "9.1.0", cluster, &[("a/one", "image", "2.0.0", NEWER)]);
        stands(
            &s,
            "9.3.0",
            cluster,
            &[("a/one", "image", unpinned, compared)],
        );
    }
    let (code, report, out) = s.report(&[]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(pins_left(&s), ["a/one image"]);
    assert_eq!(report["pins"], serde_json::json!([]), "{report}");
}

/// `west` is on another input, which this upgrade does not move. The pin
/// stays when `west` uses the file, or when its Kix cannot say.
#[test]
fn a_pin_a_cluster_outside_the_upgrade_may_need_stays() {
    let s = Setup::new();
    s.releases(vec![]);
    two_versions(&s);
    let restore = ["flake.nix", "flake.lock"].map(|f| (f, s.read(f)));
    let start = |after: &'static str, compared| {
        for (file, text) in &restore {
            s.write(file, text);
        }
        let _ = std::fs::remove_file(s.project.join("kix-upgrade.json"));
        pins(&s, &[("a/one", "image", "2.0.1", serde_json::json!({}))]);
        stands(&s, "9.1.0", "east", &[("a/one", "image", "2.0.0", NEWER)]);
        stands(&s, "9.3.0", "east", &[("a/one", "image", after, compared)]);
    };
    let west = s.project.join("fake/options-9.1.0-west.json");

    // The Kix of `west` has no list of image options.
    start("2.1.0", OLDER);
    let (code, report, out) = s.report(&[]);
    assert_eq!(code, 3, "{out}");
    assert!(
        out.contains(
            "    a/one image: 2.0.1 (2.1.0 without pins)
      This upgrade does not move west, which may use the same pin file.
      If it does, copy pins.json to a new file and pass that file to east as `pins`.
      If it does not, run: kix pin rm a/one
"
        ),
        "{out}"
    );
    assert_eq!(report["pins"][0]["result"], "shared", "{report}");
    assert_eq!(
        report["pins"][0]["other_clusters"],
        serde_json::json!(["west"])
    );
    assert_eq!(pins_left(&s), ["a/one image"]);

    // `west` uses the file, and the pin does not hold `east` back.
    start("2.0.1", SAME);
    stands(&s, "9.1.0", "west", &[("a/one", "image", "2.0.0", NEWER)]);
    let (code, report, out) = s.report(&[]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(pins_left(&s), ["a/one image"]);
    assert_eq!(report["pins"][0]["result"], "shared", "{report}");
    assert!(
        out.contains(
            "  a/one image: 2.0.1 (the same version)
    This upgrade does not move west, which may use the same pin file.
"
        ),
        "{out}"
    );

    // `west` has a pin file of its own.
    start("2.1.0", OLDER);
    let text = std::fs::read_to_string(&west).unwrap();
    std::fs::write(&west, text.replace("pins.json", "west.json")).unwrap();
    let (code, _, out) = s.report(&[]);
    assert_eq!(code, 0, "{out}");
    assert!(pins_left(&s).is_empty(), "{out}");
}

/// The pins of an instance go together over two upgrades: the first catches
/// up with one of them, and the second with the other. The first pin was not
/// ahead any more when the second upgrade started.
#[test]
fn the_pins_of_an_instance_go_when_kix_has_caught_up_with_the_last_one() {
    let s = Setup::new();
    s.releases(vec![]);
    let none = || serde_json::json!({});
    pins(
        &s,
        &[
            ("a/two", "image", "2.0.1", none()),
            ("a/two", "sidecar.image", "1.1.1", none()),
        ],
    );
    for (version, image, sidecar) in [
        ("9.1.0", ("2.0.0", NEWER), ("1.1.0", NEWER)),
        ("9.2.1", ("2.0.1", SAME), ("1.1.0", NEWER)),
        ("9.3.0", ("2.0.1", SAME), ("1.1.1", SAME)),
    ] {
        stands(
            &s,
            version,
            "east",
            &[
                ("a/two", "image", image.0, image.1),
                ("a/two", "sidecar.image", sidecar.0, sidecar.1),
            ],
        );
    }
    let (code, report, out) = s.report(&["--to", "9.2.1"]);
    assert_eq!(code, 0, "{out}");
    assert_eq!(pins_left(&s), ["a/two image", "a/two sidecar.image"]);
    assert_eq!(report["pins"].as_array().unwrap().len(), 1, "{report}");
    assert_eq!(report["pins"][0]["option"], "image");
    assert_eq!(
        report["pins"][0]["other_pins"],
        serde_json::json!(["sidecar.image"])
    );

    let (code, report, out) = s.report(&[]);
    assert_eq!(code, 0, "{out}");
    assert!(pins_left(&s).is_empty(), "{out}");
    assert_eq!(report["pins"].as_array().unwrap().len(), 2, "{report}");
}
