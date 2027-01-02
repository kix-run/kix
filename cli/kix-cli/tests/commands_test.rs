//! Consolidated CLI smoke tests: one test per command to verify basic functionality.
//! These invoke the real binary with `assert_cmd`, so they need a Kix runtime.
//! The development shell names one in `KIX_RUNTIME_DIR`.

mod common;

use assert_cmd::Command;
use predicates::prelude::*;

fn kix() -> Command {
    let mut cmd = Command::cargo_bin("kix").unwrap();
    cmd.env("NO_COLOR", "true");
    // Tests must never reach for the user's kubeconfig and hit a real
    // cluster. Pin to /dev/null so any stray client call fails fast.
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

#[test]
fn list_clusters() {
    kix()
        .args(["list", "clusters"])
        .assert()
        .success()
        .stdout(predicate::str::contains("cli-fixture"));
}

/// A format the command does not print stops it before it evaluates
/// anything.
#[test]
fn an_unsupported_format_is_refused() {
    kix()
        .args(["list", "clusters", "-o", "sarif"])
        .assert()
        .code(1)
        .stdout("")
        .stderr(predicate::str::contains("[K2184]"))
        .stderr(predicate::str::contains("-o yaml"));
}

/// A command line clap cannot parse exits 1.
#[test]
fn a_bad_command_line_exits_1() {
    kix().args(["list", "clusters", "--bogus"]).assert().code(1);
}

#[test]
fn check_prints_sarif() {
    let out = kix()
        .args(["check", "cli-fixture", "-o", "sarif"])
        .output()
        .unwrap();
    let sarif: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(sarif["version"], "2.1.0");
    assert!(sarif["runs"][0]["results"].is_array());
}

#[test]
fn build_yaml() {
    kix()
        .args(["build", "cli-fixture"])
        .assert()
        .success()
        .stdout(predicate::str::contains("apiVersion"));
}

#[test]
fn check_passes() {
    kix()
        .args(["check", "cli-fixture"])
        .assert()
        .success()
        .stdout(predicate::str::contains("pass"));
}

/// `--fail-on` changes the exit status and nothing else. The fixture cluster
/// passes every row and has a library warning, so the default exits 0 and
/// `--fail-on warning` exits 1 with the same table and a line that says why.
#[test]
fn check_fail_on_sets_the_exit_status() {
    kix()
        .args(["check", "cli-fixture", "--fail-on", "error"])
        .assert()
        .success();
    kix()
        .args(["check", "cli-fixture", "--fail-on", "warning"])
        .assert()
        .code(1)
        .stdout(predicate::str::contains("pass"))
        .stdout(predicate::str::contains("fail").not())
        .stderr(predicate::str::contains(
            "finding(s) at `warning` or above (`--fail-on warning`).",
        ));
}

/// The Kix library's warnings reach `kix check` when the evaluation passes.
/// The fixture cluster asks for more availability than its `web` package
/// supports, which the library reports only as a warning.
#[test]
fn check_shows_library_warnings() {
    let warning = "availability \"node\" was requested";
    kix()
        .args(["check", "cli-fixture"])
        .assert()
        .success()
        .stdout(predicate::str::contains("Warnings, "))
        .stdout(predicate::str::contains(warning));

    let out = kix()
        .args(["check", "cli-fixture", "-o", "json"])
        .output()
        .unwrap();
    assert!(out.status.success());
    let rows: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    let eval = rows
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["tool"] == "eval")
        .expect("an eval row");
    assert_eq!(eval["result"], "pass");
    let listed = eval["findings"].as_array().expect("eval findings");
    // The warning is a record: the instance that raised it is a field of
    // its own, and the message does not repeat it.
    let found = listed
        .iter()
        .find(|f| f["message"].as_str().unwrap_or("").contains(warning))
        .unwrap_or_else(|| panic!("the availability warning: {eval}"));
    assert_eq!(found["severity"], "warning");
    let instance = found["instance"].as_str().expect("an instance field");
    assert!(instance.contains('/'), "{found}");
    assert!(
        !found["message"].as_str().unwrap().contains(instance),
        "{found}"
    );
}

/// Every command that evaluates the cluster shows the library's warnings
/// on stderr, and keeps stdout for its own output.
#[test]
fn evaluating_commands_show_library_warnings() {
    for args in [
        ["build", "cli-fixture"].as_slice(),
        &["graph", "cli-fixture"],
        &["list", "images", "cli-fixture"],
        &["list", "resources", "cli-fixture"],
    ] {
        kix()
            .args(args)
            .assert()
            .success()
            .stderr(predicate::str::contains("Warnings, "))
            .stderr(predicate::str::contains(
                "availability \"node\" was requested",
            ))
            .stdout(predicate::str::contains("Warnings").not());
    }
}

#[test]
fn graph_tree() {
    kix()
        .args(["graph", "cli-fixture"])
        .assert()
        .success()
        .stdout(predicate::str::is_empty().not());
}

#[test]
fn list_resources_text() {
    kix()
        .args(["list", "resources", "cli-fixture"])
        .assert()
        .success()
        .stdout(predicate::str::contains("Cluster: test-cli-fixture"));
}

/// Verify that `deploy --dry-run` (equivalent to `kix plan`) with
/// `--offline` compares two builds offline and exits 2 when the
/// plan has changes.
#[test]
fn deploy_dry_run() {
    let cache = common::tempdir();
    common::own_cache(&mut kix(), cache.path())
        .args(["deploy", "cli-fixture", "--dry-run", "--yes", "--offline"])
        .assert()
        .code(2)
        .stdout(predicate::str::contains("Plan:"))
        .stdout(predicate::str::contains("Made by comparing two builds"));
}

/// Verify that `kix bundle` reads back what it writes, so a build the bundle
/// reader would refuse fails immediately.
#[test]
fn bundle_reads_back() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("cli-fixture.kixbundle");
    kix()
        .args(["bundle", "cli-fixture", "--out"])
        .arg(&file)
        .assert()
        .success();
    // A bundle is read without the flake, so the argument is the cluster's
    // name and not its flake attribute.
    kix()
        .args(["graph", "test-cli-fixture", "--bundle"])
        .arg(&file)
        .assert()
        .success();
}

/// Verify that every cluster `kix list clusters` names produces a bundle that
/// reads back as the build it was written from (`kix bundle` refuses a bundle
/// whose graph differs from the result directory's). Builds every test
/// cluster (about ten minutes), so it runs only when asked: `cargo test -p
/// kix-cli --test commands_test -- --ignored every_test_cluster_bundles`.
#[test]
#[ignore]
fn every_test_cluster_bundles() {
    let listed = kix()
        .args(["list", "clusters", "-o", "json"])
        .output()
        .unwrap();
    assert!(listed.status.success());
    let clusters: Vec<String> = serde_json::from_slice(&listed.stdout).unwrap();
    let dir = tempfile::tempdir().unwrap();
    let mut failed = Vec::new();
    for name in &clusters {
        let out = kix()
            .args(["--quiet", "bundle", name, "--out"])
            .arg(dir.path().join(format!("{name}.kixbundle")))
            .output()
            .unwrap();
        if !out.status.success() {
            failed.push(format!("{name}: {}", String::from_utf8_lossy(&out.stderr)));
        }
    }
    assert!(!clusters.is_empty());
    assert!(failed.is_empty(), "{}", failed.join("\n"));
}

/// Verify that the repository flake's evaluation-only checks pass when Kix
/// renders their Helm charts: the `pi-wiring-cluster-<name>` check of each
/// cluster and `every-package-evaluates`. Verify too that no package holds an
/// `accept` entry that matches no finding. Plain `nix flake check` stops at
/// the first chart, because only `kix` renders charts. Evaluates every
/// cluster, so it runs only when asked: `cargo test -p kix-cli --test
/// commands_test -- --ignored flake_checks_evaluate_with_helm`.
#[test]
#[ignore]
fn flake_checks_evaluate_with_helm() {
    let repo = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .unwrap()
        .parent()
        .unwrap();
    let system = kix::eval::nix::current_system();
    let mut failed = Vec::new();
    let mut evaluated = 0;
    let checks = format!(".#checks.{system}");
    let names = kix::eval::nix::eval_with_helm(
        repo,
        &[
            &checks,
            "--apply",
            "c: builtins.concatStringsSep \" \" (builtins.attrNames c)",
        ],
        &[],
        &kix::version::policy::LibraryVersion::Unknown,
        &|_| {},
    )
    .unwrap();
    for name in names
        .split_whitespace()
        .filter(|n| n.starts_with("pi-wiring-cluster-") || *n == "every-package-evaluates")
    {
        evaluated += 1;
        let attr = format!("{checks}.{name}.drvPath");
        if let Err(e) = kix::eval::nix::eval_with_helm(
            repo,
            &[&attr],
            &[],
            &kix::version::policy::LibraryVersion::Unknown,
            &|_| {},
        ) {
            failed.push(format!("{name}: {e}"));
        }
    }
    assert!(evaluated > 0);
    assert!(failed.is_empty(), "{}", failed.join("\n"));

    // A cluster build skips an unused `accept` entry on a rule that depends
    // on cluster settings, so this check is the one place every stale entry
    // of a package in this repository fails.
    let unused = kix::eval::nix::eval_with_helm(
        repo,
        &[
            &format!("{checks}.every-package-evaluates.findingsOfRule"),
            "--apply",
            r#"f: builtins.concatStringsSep "\n" (builtins.concatLists (builtins.attrValues (builtins.mapAttrs (package: map (finding: "${package}: ${finding.message}")) (f "scorecard.unusedAcceptance"))))"#,
        ],
        &[],
        &kix::version::policy::LibraryVersion::Unknown,
        &|_| {},
    )
    .unwrap();
    assert!(
        unused.trim().is_empty(),
        "a package accepts a finding that its rule does not report:\n{unused}"
    );
}

/// Verify that an instance naming one resource under two parts still produces
/// a bundle `kix bundle` reads back.
#[test]
fn bundle_reads_back_an_aliased_resource() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("bundle-alias.kixbundle");
    kix()
        .args(["bundle", "bundle-alias", "--out"])
        .arg(&file)
        .assert()
        .success();
}

/// Verify that both a platform hosting a consumer and the consumer itself
/// (which renders no Namespace for namespaces the platform creates) produce
/// bundles `kix bundle` reads back.
#[test]
fn bundle_reads_back_a_platform_and_its_consumer() {
    let dir = tempfile::tempdir().unwrap();
    for name in ["consumers-platform", "consumers-acme"] {
        kix()
            .args(["bundle", name, "--out"])
            .arg(dir.path().join(format!("{name}.kixbundle")))
            .assert()
            .success();
    }
}

#[test]
fn export_interface_prints_and_writes_consumer_json() {
    let printed = kix()
        .args(["export", "consumers-platform", "--interface", "acme"])
        .output()
        .unwrap();
    assert!(
        printed.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&printed.stderr)
    );
    let parsed: serde_json::Value = serde_json::from_slice(&printed.stdout).unwrap();
    assert_eq!(parsed["consumer"], "acme");

    let dir = tempfile::tempdir().unwrap();
    let out_file = dir.path().join("nested/acme.json");
    kix()
        .args([
            "export",
            "consumers-platform",
            "--interface",
            "acme",
            "--out",
        ])
        .arg(&out_file)
        .assert()
        .success();
    assert_eq!(std::fs::read(&out_file).unwrap(), printed.stdout);

    // Refuses to overwrite without --force, overwrites with --force.
    kix()
        .args([
            "export",
            "consumers-platform",
            "--interface",
            "acme",
            "--out",
        ])
        .arg(&out_file)
        .assert()
        .code(1)
        .stderr(predicate::str::contains("--force"));
    kix()
        .args([
            "export",
            "consumers-platform",
            "--interface",
            "acme",
            "--out",
        ])
        .arg(&out_file)
        .arg("--force")
        .assert()
        .success();

    // Unknown consumer lists declared consumers.
    kix()
        .args(["export", "consumers-platform", "--interface", "unknown"])
        .assert()
        .code(1)
        .stderr(predicate::str::contains("Declared consumers: acme"));
}

#[test]
fn out_prints_instance_summary_field_and_parts() {
    let summary = kix()
        .args(["out", "cli-fixture", "store", "-o", "json"])
        .output()
        .unwrap();
    assert!(
        summary.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&summary.stderr)
    );
    let parsed: serde_json::Value = serde_json::from_slice(&summary.stdout).unwrap();
    assert_eq!(parsed["instance"], "store");
    assert!(parsed["attributes"].is_object());

    kix()
        .args(["out", "cli-fixture", "store", "name"])
        .assert()
        .success()
        .stdout("store\n");

    let parts = kix()
        .args(["out", "cli-fixture", "store", "--parts", "-o", "json"])
        .output()
        .unwrap();
    assert!(
        parts.status.success(),
        "stderr: {}",
        String::from_utf8_lossy(&parts.stderr)
    );
    let parts_json: Vec<String> = serde_json::from_slice(&parts.stdout).unwrap();
    assert!(parts_json.contains(&"root".to_string()), "{parts_json:?}");
}

#[test]
fn nonexistent_cluster_fails() {
    kix()
        .args(["build", "nonexistent"])
        .assert()
        .failure()
        .stderr(predicate::str::contains("is not defined in this project"));
}

#[test]
fn pin_rm_removes_package_and_instance_pins_and_errors_when_missing() {
    let dir = tempfile::tempdir().unwrap();
    let file = dir.path().join("pins.json");
    let digest = format!("sha256:{}", "a".repeat(64));

    for (key, repo) in [("nginx", "docker.io/library/nginx"), ("ns/app", "r/app")] {
        kix()
            .args([
                "pin",
                "set",
                key,
                "--init",
                "--repository",
                repo,
                "--tag",
                "1.0",
                "--digest",
                &digest,
            ])
            .arg("--pins-file")
            .arg(&file)
            .assert()
            .success();
    }

    let doc: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
    assert_eq!(doc["version"], 2);

    kix()
        .args(["pin", "rm", "nginx", "--pins-file"])
        .arg(&file)
        .assert()
        .success()
        .stdout(predicate::str::contains("removed nginx"));

    kix()
        .args(["pin", "rm", "ns/app", "--pins-file"])
        .arg(&file)
        .assert()
        .success()
        .stdout(predicate::str::contains("removed ns/app image"));

    let doc: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
    assert_eq!(doc["version"], 1);
    assert!(doc.get("instances").is_none());

    kix()
        .args(["pin", "rm", "nginx", "--pins-file"])
        .arg(&file)
        .assert()
        .failure()
        .stderr(
            predicate::str::contains("has no pin named").and(predicate::str::contains("'nginx'")),
        );
}

/// Without a runtime, a command that runs Nix stops with the error that says
/// where Kix looked, and never runs `nix` from `PATH`. `kix doctor` reports
/// the same problem, and `kix --version` still works.
#[test]
fn without_a_runtime_kix_refuses_to_run_programs() {
    // A `nix` on PATH that would succeed if Kix ran it.
    let bin = tempfile::tempdir().unwrap();
    let fake = bin.path().join("nix");
    common::write_executable(&fake, "#!/bin/sh\necho 'fake nix ran' >&2\nexit 0\n");
    let path = format!("{}:/usr/bin:/bin", bin.path().display());

    let without_runtime = || {
        let mut cmd = kix();
        cmd.env_remove("KIX_RUNTIME_DIR").env("PATH", &path);
        cmd
    };

    without_runtime()
        .args(["build", "cli-fixture"])
        .assert()
        .failure()
        .stderr(
            predicate::str::contains("could not find the Kix runtime")
                .and(predicate::str::contains("KIX_RUNTIME_DIR (not set)"))
                .and(predicate::str::contains("fake nix ran").not()),
        );

    without_runtime().arg("doctor").assert().failure().stdout(
        predicate::str::contains("✗ Kix runtime: not usable")
            .and(predicate::str::contains("could not find the Kix runtime")),
    );

    without_runtime().arg("--version").assert().success();
}

/// A project's kix.toml chooses the builder. `kix doctor` reports the choice,
/// and a builder or setting this version of Kix cannot use stops a command before it
/// runs Nix.
#[test]
fn kix_toml_chooses_the_builder() {
    let project = tempfile::tempdir().unwrap();
    let flake = project.path().display().to_string();
    let file = project.path().join("kix.toml");
    let run = |args: &[&str]| {
        let mut cmd = kix();
        cmd.env_remove("KIX_TEST_BUILDER")
            .env_remove("KIX_STORE_ROOT")
            .args(["--flake", &flake])
            .args(args);
        cmd
    };

    run(&["doctor"])
        .assert()
        .success()
        .stdout(predicate::str::contains("✓ Builder: kix (default)"));

    std::fs::write(&file, "builder = \"remote\"\n").unwrap();
    run(&["build", "cli-fixture"])
        .assert()
        .failure()
        .stderr(predicate::str::contains(
            "remote builders are not supported yet",
        ));
    run(&["doctor"]).assert().failure().stdout(
        predicate::str::contains("✗ Builder: remote (set in").and(predicate::str::contains(
            "remote builders are not supported yet",
        )),
    );

    std::fs::write(&file, "builder = \"kix\"\nbuidler = \"nix\"\n").unwrap();
    run(&["list", "clusters"])
        .assert()
        .failure()
        .stderr(predicate::str::contains("`buidler`"));

    std::fs::write(&file, "builder = \"kix\"\n").unwrap();
    run(&["doctor"])
        .assert()
        .success()
        .stdout(predicate::str::contains("✓ Builder: kix (set in"));
}

/// `kix inspect` exits 0 for a file that passes its check, and 1, with the
/// summary still printed, for one whose manifest no longer matches its
/// SHA-256. It needs no project, so it runs outside one.
#[test]
fn inspect_exits_1_when_a_check_fails() {
    let fixture =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../kix/tests/fixtures/plan.kixplan");
    let dir = tempfile::tempdir().unwrap();
    kix()
        .current_dir(dir.path())
        .args(["inspect", fixture.to_str().unwrap(), "-o", "json"])
        .assert()
        .success()
        .stdout(predicate::str::contains(r#""passed": true"#));

    let mut bytes = std::fs::read(&fixture).unwrap();
    // The seek table and its footer end the file; the byte before them is
    // in the last data frame.
    let frames = u32::from_le_bytes(bytes[bytes.len() - 9..bytes.len() - 5].try_into().unwrap());
    let table = 8 + 8 * frames as usize + 9;
    let at = bytes.len() - table - 1;
    bytes[at] ^= 1;
    let tampered = dir.path().join("tampered.kixplan");
    std::fs::write(&tampered, bytes).unwrap();
    kix()
        .current_dir(dir.path())
        .args(["inspect", tampered.to_str().unwrap()])
        .assert()
        .code(1)
        .stdout(predicate::str::contains("FAILED"));
    kix()
        .current_dir(dir.path())
        .args(["inspect", tampered.to_str().unwrap(), "--plan"])
        .assert()
        .code(1)
        .stdout(predicate::str::is_empty());
}

/// A build of a project that Kix's local store does not hold leaves no copy
/// of the project there. A copy for each state of the working tree would fill
/// the disk.
#[test]
fn a_build_does_not_copy_the_project_into_the_store() {
    use std::process::Command;

    let repo = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .nth(2)
        .unwrap();
    let project = common::tempdir();
    let dir = project.path();
    let run = |cmd: &mut Command| {
        let out = cmd.current_dir(dir).output().unwrap();
        assert!(out.status.success(), "{cmd:?}: {out:?}");
    };

    let lock: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(repo.join("flake.lock")).unwrap()).unwrap();
    let nixpkgs = lock["nodes"]["nixpkgs"]["locked"]["rev"].as_str().unwrap();
    let flake = format!(
        r#"{{
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/{nixpkgs}";
  inputs.kix.url = "git+file://{}?dir=kix";
  outputs =
    inputs:
    inputs.kix.lib.mkFlake {{
      inherit inputs;
      clusters.demo = ./cluster.nix;
    }};
}}
"#,
        repo.display()
    );
    std::fs::write(dir.join("flake.nix"), flake).unwrap();
    std::fs::copy(
        repo.join("clusters/test-cli-fixture.nix"),
        dir.join("cluster.nix"),
    )
    .unwrap();
    // The name of the temporary folder differs in each run, so the store
    // cannot hold a copy of this project from an earlier one.
    let marker = dir.file_name().unwrap().to_str().unwrap();
    std::fs::write(dir.join("marker"), marker).unwrap();

    let nix =
        kix::runtime::program_path(kix::runtime::Tool::Nix, kix::runtime::Want::Shipped).unwrap();
    run(Command::new("git").args(["init", "-q"]));
    run(Command::new("git").args(["add", "-A"]));
    run(Command::new(nix).args([
        "--extra-experimental-features",
        "nix-command flakes",
        "flake",
        "lock",
        // The Kix repository may have uncommitted changes.
        "--allow-dirty-locks",
    ]));
    run(Command::new("git").args(["add", "-A"]));

    // The test reads Kix's own store, so it always uses the `kix` builder.
    let store = kix::eval::store::bundled_store_root();
    kix()
        .current_dir(dir)
        .env_remove("KIX_TEST_BUILDER")
        .env("KIX_STORE_ROOT", &store)
        .args(["build", "demo"])
        .assert()
        .success()
        .stdout(predicate::str::contains("apiVersion"));

    let copies: Vec<_> = std::fs::read_dir(store.join("nix/store"))
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .filter(|path| {
            std::fs::read_to_string(path.join("marker")).is_ok_and(|text| text == marker)
        })
        .collect();
    assert!(copies.is_empty(), "copies of the project: {copies:?}");
}
