//! Deploy-specific integration tests.

mod common;

use assert_cmd::Command;
use predicates::prelude::*;

fn kix() -> Command {
    let mut cmd = Command::cargo_bin("kix").unwrap();
    cmd.env("NO_COLOR", "true");
    // Belt-and-braces: tests must never reach for the user's kubeconfig and
    // hit a real cluster. `--offline --dry-run` should be
    // entirely offline, but if any future change introduces a stray client
    // call we'd rather fail fast against `/dev/null` than auth against
    // whatever cluster the developer happens to be pointed at.
    cmd.env("KUBECONFIG", "/dev/null");
    cmd.env_remove("KUBE_CONTEXT");
    let repo_root = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap();
    cmd.current_dir(repo_root);
    cmd
}

/// `deploy --dry-run` runs `kix plan`. With `--offline` and no
/// cached build it compares the build with nothing, offline, so every
/// package is added, the plan says no cluster was read, and the exit status
/// is 2 because the plan has changes.
#[test]
fn deploy_dry_run_shows_plan() {
    let cache = common::tempdir();
    kix()
        .env("XDG_CACHE_HOME", cache.path())
        .args(["deploy", "cli-fixture", "--dry-run", "--yes", "--offline"])
        .assert()
        .code(2)
        .stderr(predicate::str::contains("Warnings, "))
        .stdout(predicate::str::contains("Plan:"))
        .stdout(predicate::str::contains("added"))
        .stdout(predicate::str::contains(
            "Made by comparing two builds, with no cluster read.",
        ));
}

#[test]
fn apply_is_refused() {
    kix()
        .args(["apply", "cli-fixture", "--dry-run", "--yes", "--offline"])
        .assert()
        .code(1)
        .stderr(predicate::str::contains("[K9947]"))
        .stderr(predicate::str::contains("`kix deploy`"));
}

/// `kix plan --out` writes a plan file that reads back as a plan made
/// from builds, with the build's graph and each added object's manifest.
#[test]
fn plan_save_writes_the_plan_file() {
    let dir = common::tempdir();
    let path = dir.path().join("plan.kixplan");
    let cache = common::tempdir();
    kix()
        .env("XDG_CACHE_HOME", cache.path())
        .args(["plan", "cli-fixture", "--offline", "--out"])
        .arg(&path)
        .assert()
        .code(2)
        .stderr(predicate::str::contains("Saved the plan to"))
        .stderr(predicate::str::contains("Warnings, "));
    let file = std::fs::File::open(&path).unwrap();
    let (mut file, _) = kix::plan::file::PlanFile::verify(file).expect("a valid plan file");
    let header = file.header().clone();
    let doc = &header.plan;
    // The plan carries the library's warnings for its build, each with the
    // instance that raised it.
    assert!(
        doc.warnings
            .iter()
            .any(|w| w.instance.is_some()
                && w.message.contains("availability \"node\" was requested")),
        "{:?}",
        doc.warnings
    );
    assert_eq!(doc.made_by, kix::plan::document::MadeBy::Builds);
    assert!(doc.conflicts.items().is_empty());
    assert!(!doc.packages.added.is_empty());
    assert!(doc.packages.added.iter().all(|p| p.manifests.is_none()));
    assert!(
        doc.build.store_path.starts_with("/nix/store/"),
        "{}",
        doc.build.store_path
    );
    assert!(doc.build.identity_hash.is_some());
    assert_eq!(
        doc.flags.as_ref().map(|f| f.prune),
        Some(kix::cluster::scheduler::PrunePolicy::WarnOnly)
    );
    // A first deploy writes every object of the build, each as added.
    let writes = &doc.objects.as_ref().expect("objects").writes;
    assert!(!writes.is_empty());
    assert!(
        writes
            .iter()
            .all(|w| w.change == kix::plan::document::WriteChange::Added)
    );
    assert!(!header.graph.nodes.is_empty());
    let (id, shown) = header.shown.iter().next().expect("an added object");
    assert!(shown.old.is_none() && shown.new.is_some());
    let manifest = file.new_manifest(id).unwrap().expect("its new manifest");
    assert!(manifest["kind"].is_string());
}

/// `kix plan -o json` prints the plan document, the same document that
/// `kix plan --read-only -o json` prints, and `--detail fields` adds the
/// field changes of each modified object.
#[test]
fn plan_prints_the_plan_document_as_json_and_yaml() {
    let cache = common::tempdir();
    let out = kix()
        .env("XDG_CACHE_HOME", cache.path())
        .args(["plan", "cli-fixture", "--offline", "-o", "json"])
        .assert()
        .code(2)
        .get_output()
        .stdout
        .clone();
    let doc: serde_json::Value = serde_json::from_slice(&out).expect("stdout is JSON");
    assert_eq!(doc["cluster"], "test-cli-fixture", "{doc}");
    assert!(doc["packages"].is_object(), "{doc}");
    let yaml = kix()
        .env("XDG_CACHE_HOME", cache.path())
        .args(["plan", "cli-fixture", "--offline", "-o", "yaml"])
        .assert()
        .code(2)
        .get_output()
        .stdout
        .clone();
    let yaml = String::from_utf8(yaml).unwrap();
    assert!(yaml.contains("cluster: test-cli-fixture"), "{yaml}");
}

/// `kix deploy --plan` reads only plan files: a JSON plan is refused before
/// anything is built, as is a plan file with one byte changed.
#[test]
fn deploy_plan_refuses_json_and_a_changed_plan_file() {
    let dir = common::tempdir();
    let json = dir.path().join("plan.json");
    std::fs::write(&json, "{}").unwrap();
    kix()
        .args(["deploy", "cli-fixture", "--dry-run", "--plan"])
        .arg(&json)
        .assert()
        .code(1)
        .stderr(predicate::str::contains("not a valid `.kixplan` archive"));

    let saved = dir.path().join("plan.kixplan");
    let cache = common::tempdir();
    kix()
        .env("XDG_CACHE_HOME", cache.path())
        .args(["plan", "cli-fixture", "--offline", "--out"])
        .arg(&saved)
        .assert()
        .code(2);
    let mut bytes = std::fs::read(&saved).unwrap();
    let last = bytes.len() - 1;
    bytes[last] ^= 1;
    std::fs::write(&saved, bytes).unwrap();
    kix()
        .args(["deploy", "cli-fixture", "--dry-run", "--plan"])
        .arg(&saved)
        .assert()
        .code(1)
        .stderr(predicate::str::contains("cannot read the plan"));
}

/// Flake attribute `cli-fixture` builds the cluster named
/// `test-cli-fixture`. The local activation cache, like the Activation
/// records, is keyed by that name, so a deploy of `cli-fixture` finds the
/// build cached as `test-cli-fixture` and plans against it instead of
/// reporting a first deploy.
#[test]
fn deploy_reads_the_cache_under_the_cluster_name_not_the_attribute() {
    let repo = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap();
    let index = kix::eval::nix::eval_activation_index(repo, "cli-fixture", &[], &|_| {})
        .expect("the cluster evaluates");

    let cache = common::tempdir();
    let activations = cache.path().join("kix/activations");
    std::fs::create_dir_all(&activations).unwrap();
    std::fs::write(
        activations.join("test-cli-fixture.path"),
        index.to_string_lossy().as_bytes(),
    )
    .unwrap();

    kix()
        .env("XDG_CACHE_HOME", cache.path())
        .args(["deploy", "cli-fixture", "--dry-run", "--yes", "--offline"])
        .assert()
        .success()
        .stdout(predicate::str::contains(
            "Loading previous deployment from local cache",
        ))
        .stdout(predicate::str::contains("First deploy").not());
}

/// `kix deploy --log-format json` keeps stdout to the log: the build, the
/// plan and everything else a person reads before the run go to stderr.
/// Offline the deploy stops when it connects to apply, after the plan.
#[test]
fn the_json_deploy_log_has_stdout_to_itself() {
    let cache = common::tempdir();
    let out = kix()
        .env("XDG_CACHE_HOME", cache.path())
        .args([
            "deploy",
            "cli-fixture",
            "--offline",
            "--yes",
            "--log-format",
            "json",
        ])
        .assert()
        .failure()
        .get_output()
        .clone();
    let stdout = String::from_utf8(out.stdout).unwrap();
    for line in stdout.lines() {
        serde_json::from_str::<serde_json::Value>(line)
            .unwrap_or_else(|e| panic!("stdout line is not JSON ({e}): {line}"));
    }
    let stderr = String::from_utf8(out.stderr).unwrap();
    assert!(stderr.contains("Cluster test-cli-fixture:"), "{stderr}");
    assert!(
        stderr.contains("No previous deployment in local cache. First deploy."),
        "{stderr}"
    );
    assert!(stderr.contains("failed to connect to cluster"), "{stderr}");
}

/// `kix deploy --dry-run` without `--plan` prints no JSON, and says so in
/// its own name.
#[test]
fn deploy_dry_run_refuses_json_in_its_own_name() {
    kix()
        .args([
            "deploy",
            "cli-fixture",
            "--dry-run",
            "--offline",
            "-o",
            "json",
        ])
        .assert()
        .code(1)
        .stderr(predicate::str::contains(
            "`kix deploy --dry-run` cannot print json output",
        ))
        .stderr(predicate::str::contains("--out FILE.kixplan"));
}

/// `kix plan -o markdown`, the form a pull request comment takes, lists the
/// library's warnings for the build.
#[test]
fn plan_markdown_lists_library_warnings() {
    let cache = common::tempdir();
    kix()
        .env("XDG_CACHE_HOME", cache.path())
        .args(["plan", "cli-fixture", "--offline", "-o", "markdown"])
        .assert()
        .code(2)
        .stdout(predicate::str::contains("#### :warning: Warnings ("))
        .stdout(predicate::str::contains(
            "availability \"node\" was requested",
        ));
}
