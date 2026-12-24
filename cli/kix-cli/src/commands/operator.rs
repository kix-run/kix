//! Operator-mode helpers for CLI commands.
//!
//! When `--operator` is passed to deploy/rollback/gc, the CLI delegates
//! the actual cluster mutation to the kix-operator. The CLI creates or patches
//! Activation CRs and watches their status for progress, rather than calling
//! the reconcile engine directly.

use std::time::Duration;

use kix::cluster::activation::{Record, Records, WaveStatus};
use kix::manifest::lifecycle::{
    PHASE_ACTIVE, PHASE_DEGRADED, PHASE_DEPLOYING, PHASE_FAILED, PHASE_QUEUED, PHASE_SUPERSEDED,
};
use kube::client::Client;
use miette::{Result, miette};
use serde_json::Value;

use crate::client;
use kix::cluster::binding::Connection;
use kix::cluster::discovery;
use kix::cluster::session::LazySession;

use crate::output;

/// Connect to the cluster through `session`, run the domain gate, and
/// verify that Activation records are readable.
pub async fn connect_and_verify(session: &LazySession) -> Result<(Client, Records, Connection)> {
    let session = client::connect(session)
        .await
        .map_err(|e| miette!("failed to connect to cluster: {e}"))?;
    let (client, connection) = (session.client().clone(), session.connection().clone());
    let records = open_records(&client).await?;

    crate::say!("  {} Activation CRD found", output::green("✓"));

    Ok((client, records, connection))
}

/// Discover and open the cluster's Activation records, verifying read access.
async fn open_records(client: &Client) -> Result<Records> {
    let discovery = discovery::discover_kix_groups(client)
        .await
        .map_err(|e| miette!("{e}"))?;
    let records = Records::open_installed(client, &discovery).map_err(|e| miette!("{e}"))?;
    records.reachable().await.map_err(|e| {
        miette!(
            "could not read deployment records on this Kubernetes cluster\n  \
             Nothing was changed on the cluster.\n\n  \
             Kubernetes API error:\n    \
             {e}\n\n  \
             Next:\n    \
             Check which cluster your kubeconfig points at (`kubectl config current-context` or pass `--context <name>`), verify that your Kubernetes account has permission to read `activations.{}`, and make sure the cluster has been deployed at least once with `kix deploy <cluster>`.",
            kix::manifest::keys::GROUP
        )
    })?;
    Ok(records)
}

/// The id of the change record that made the `--operator` commands refuse an
/// operator that does not take the deploy lock.
pub(crate) const HEAD_LOCK_ID: &str = "K9557";

/// Refuse to hand the operator a request when it has not published that it
/// handles requests and takes the deploy lock (`kix.run/operator-features`
/// on the Activation CRD). An operator from before requests would ignore
/// the request, and the command would wait for an answer that never comes.
/// An operator from before the lock would deploy beside it.
pub async fn require_features(client: &Client) -> Result<()> {
    use kix::cluster::activation::features;
    let version = kix::version::running();
    let found = features::read(client).await.map_err(|e| {
        miette!(
            "could not read CustomResourceDefinition `{crd}` to check the Kix operator's features\n  \
             Nothing was applied to the cluster.\n\n  \
             Kubernetes API error:\n    \
             {e}\n\n  \
             Next:\n    \
             Check that your Kubernetes account has permission to read CustomResourceDefinition `{crd}`, then run the command again.",
            crd = kix::manifest::keys::ACTIVATIONS_CRD,
        )
    })?;
    let missing: Vec<&str> = [features::REQUESTS, features::HEAD_LOCK, features::REVISIONS]
        .into_iter()
        .filter(|f| !found.handles(f))
        .collect();
    if missing.is_empty() {
        return Ok(());
    }
    let listed = missing
        .iter()
        .map(|f| format!("`{f}`"))
        .collect::<Vec<_>>()
        .join(" and ");
    Err(miette!(
        "[{HEAD_LOCK_ID}] the Kix operator on this cluster has not reported {listed} support on `{crd}`\n  \
         Nothing was applied to the cluster.\n\n  \
         Why:\n    \
         CustomResourceDefinition `{crd}` does not list {listed} in its `{key}` annotation. \
         `--operator` commands require an operator that reads `spec.request` (`{requests}`), takes the cluster's deploy lock before making changes (`{lock}`), and records deployed objects in revisions (`{revisions}`). \
         Because the operator writes `{key}` at startup, it is either older than Kix {version}, still starting, or missing permission to patch `{crd}`.\n\n  \
         Next:\n    \
         Make sure the Kix operator is running Kix {version} or newer and its Kubernetes account can patch CustomResourceDefinition `{crd}`, then wait for it to start (or restart it) and run the command again.",
        key = kix::manifest::keys::OPERATOR_FEATURES,
        crd = kix::manifest::keys::ACTIVATIONS_CRD,
        requests = features::REQUESTS,
        lock = features::HEAD_LOCK,
        revisions = features::REVISIONS,
    ))
}

/// Refuse to change Kix cluster `cluster` when a record of it is driven by a
/// Kix operator older than this Kix
/// ([`kix::cluster::activation::features::operator_without_revisions`]).
/// A Kubernetes cluster that serves no Activation kind has no such record.
/// Only Kix's own API groups are discovered, so an unavailable add-on API
/// does not stop a deploy here.
pub(crate) async fn refuse_older_operator(client: &Client, cluster: &str) -> Result<()> {
    let discovery = kix::cluster::discovery::discover_kix_groups(client)
        .await
        .map_err(|e| miette!("{e}"))?;
    let opened = Records::open(client, &discovery).map_err(|e| miette!("{e}"))?;
    let Some(records) = opened.records() else {
        return Ok(());
    };
    match kix::cluster::activation::features::operator_without_revisions(client, records, cluster)
        .await
    {
        Ok(None) => Ok(()),
        Ok(Some(refusal)) => Err(miette!("{refusal}")),
        Err(e) => Err(miette!("{e}")),
    }
}

/// Create or update an Activation CR to trigger operator reconciliation.
///
/// The CR is created without a phase. The operator treats it as Queued and
/// advances it through Deploying to Active. `kubernetes_uid` is the build's
/// `cluster.kubernetes.uid`, which the record carries as a label. `built` is
/// the build's own record, whose `spec` the submitted one takes over.
///
/// The command holds no deploy lock, so it writes no revisions and no map of
/// them. The operator writes both when it deploys the record.
///
/// `accepted` lists the objects whose replace deletes their data and that the
/// person who ran the command accepted. The operator reads the list from the
/// record.
#[allow(clippy::too_many_arguments)]
pub async fn apply_activation(
    records: &Records,
    activation_name: &str,
    cluster_name: &str,
    source_path: &str,
    identity_hash: Option<&str>,
    kubernetes_uid: Option<&str>,
    built: Option<&Value>,
    receipt: Option<&Value>,
    accepted: &std::collections::BTreeSet<kix::manifest::types::ResourceId>,
) -> Result<String> {
    let request = kix::cluster::activation::new_request();
    records
        .submit(
            activation_name,
            cluster_name,
            source_path,
            identity_hash,
            kubernetes_uid,
            built,
            &request,
            accepted,
        )
        .await
        .map_err(|e| miette!("{e}"))?;

    // The operator has no source tree, so it cannot compute provenance. The
    // CLI that submitted this activation does, so it writes the receipt here.
    if let Some(receipt) = receipt {
        records
            .write_receipt(activation_name, receipt)
            .await
            .map_err(|e| miette!("failed to record the deploy receipt: {e}"))?;
    }

    Ok(request)
}

/// Terminal outcome of an operator-reconciled Activation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Reconciled {
    Active,
    /// Every resource was attempted and some failed. The record is current,
    /// and the command that waited on it exits non-zero.
    Degraded,
}

/// Tracks which progress lines have already been printed across poll ticks.
#[derive(Default)]
struct Progress {
    seen_deploying: bool,
    waves_done: usize,
    /// The failed attempts already reported, from `status.failedAttempts`.
    attempts_reported: u32,
}

impl Progress {
    /// Return any new progress lines since the previous poll of `act`.
    fn lines(&mut self, act: &Record) -> Vec<String> {
        let mut lines = Vec::new();
        if !self.seen_deploying && act.phase == PHASE_DEPLOYING {
            self.seen_deploying = true;
            lines.push(format!(
                "  {} Operator is reconciling ({} waves)...",
                output::dim("•"),
                act.total_waves,
            ));
        }
        // Each attempt of the operator starts the list of waves again.
        if act.waves.len() < self.waves_done {
            self.waves_done = 0;
        }
        for (i, wave) in act.waves.iter().enumerate().skip(self.waves_done) {
            let (mark, status) = match wave.status {
                WaveStatus::Complete => (output::green("✓"), output::green("Complete")),
                WaveStatus::Failed => (output::red("✗"), output::red("Failed")),
                WaveStatus::Pending => continue,
            };
            lines.push(format!(
                "  {mark} Wave {}: {status} ({}/{} applied, {} failed)",
                i + 1,
                wave.applied,
                wave.resource_count,
                wave.failed,
            ));
            self.waves_done = i + 1;
        }
        // The operator counts each attempt that fails, and retries the
        // record while it stays Deploying, or Queued when the attempt failed
        // before the deploy began.
        let retrying = matches!(act.phase.as_str(), PHASE_DEPLOYING | PHASE_QUEUED | "");
        if retrying && act.failed_attempts > self.attempts_reported {
            self.attempts_reported = act.failed_attempts;
            lines.push(format!(
                "  {} Attempt {} failed. The Kix operator will retry in 30 seconds.",
                output::red("✗"),
                act.failed_attempts,
            ));
            if let Some(reason) = act.failure_reason.as_deref().and_then(|r| r.lines().next()) {
                lines.push(format!("    {reason}"));
            }
        }
        lines
    }
}

/// Watch an Activation CR's status until the operator has run `request` on
/// it.
///
/// Waits until the operator starts the request, so a phase the record had
/// before (such as Active for the build already deployed) is not taken for
/// the answer. Polls the Activation status periodically, printing wave
/// progress as it happens. Returns when the operator has finished the
/// request and `status.phase` is `Active` or `Degraded`; `Failed`,
/// `Superseded`, and a 10 minute timeout are errors.
pub async fn watch_activation_progress(
    records: &Records,
    activation_name: &str,
    request: &str,
) -> Result<Reconciled> {
    let poll_interval = Duration::from_secs(2);
    let timeout = Duration::from_secs(600);
    let start = tokio::time::Instant::now();

    let mut progress = Progress::default();

    loop {
        if start.elapsed() > timeout {
            return Err(miette!(
                "timed out after {} seconds waiting for the Kix operator to finish Activation '{activation_name}'. This stops only the local wait and does not cancel the deploy on the cluster. Check progress with `kubectl describe activation {activation_name}`, and verify that the Kix operator pod is running.",
                timeout.as_secs(),
            ));
        }

        let act = records
            .get(activation_name)
            .await
            .map_err(|e| miette!("{e}"))?
            .ok_or_else(|| miette!("Activation '{activation_name}' no longer exists"))?;
        if act.started_request.as_deref() != Some(request) {
            tokio::time::sleep(poll_interval).await;
            continue;
        }
        let phase = act.phase.as_str();
        for line in progress.lines(&act) {
            crate::say!("{line}");
        }

        // A run of the request on a record that stays current, such as a
        // redeploy of the build already deployed, that the operator could
        // not finish.
        if let Some(failed) = act.failed_request.as_ref().filter(|f| f.request == request) {
            return Err(miette!(
                "Operator reconciliation failed for '{}': {}",
                activation_name,
                failed.reason,
            ));
        }

        // Completion: phase is Active or Degraded (deploy finished, possibly
        // with failures; Activation status contains the failed-resource list.)
        let finished = act.finished_request.as_deref() == Some(request);
        if finished && (phase == PHASE_ACTIVE || phase == PHASE_DEGRADED) {
            let phase_colored = if phase == PHASE_ACTIVE {
                output::green(phase)
            } else {
                output::yellow(phase)
            };
            crate::say!(
                "  {} Activation '{}' is {}",
                output::green("✓"),
                activation_name,
                phase_colored,
            );
            return Ok(if phase == PHASE_ACTIVE {
                Reconciled::Active
            } else {
                Reconciled::Degraded
            });
        }

        // Check for Superseded (another activation took over)
        if phase == PHASE_SUPERSEDED {
            return Err(miette!(
                "Activation '{}' was superseded by a newer activation",
                activation_name
            ));
        }

        if phase == PHASE_FAILED {
            return Err(miette!(
                "Operator reconciliation failed for '{}': {}",
                activation_name,
                act.failure_reason.as_deref().unwrap_or("unknown error"),
            ));
        }

        tokio::time::sleep(poll_interval).await;
    }
}

/// Wait for an Activation CR to be fully deleted (finalizer cleanup complete).
pub async fn wait_for_deletion(records: &Records, activation_name: &str) -> Result<()> {
    let poll_interval = Duration::from_secs(2);
    let timeout = Duration::from_secs(300);
    let start = tokio::time::Instant::now();

    loop {
        if start.elapsed() > timeout {
            return Err(miette!(
                "timed out waiting for Activation '{}' to be deleted",
                activation_name
            ));
        }

        match records.get(activation_name).await {
            Ok(Some(act)) => {
                if act.deleting && !output::quiet() {
                    eprint!("\r  {} Finalizer cleanup in progress...", output::dim("•"),);
                }
            }
            Ok(None) => {
                crate::esay!();
                crate::say!(
                    "  {} Activation '{}' deleted",
                    output::green("✓"),
                    activation_name,
                );
                return Ok(());
            }
            Err(e) => {
                return Err(miette!("{e}"));
            }
        }

        tokio::time::sleep(poll_interval).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use kix::cluster::fake_api::FakeApi;
    use kix::manifest::keys;
    use kix::manifest::lifecycle::RECORD_KIND;
    use serde_json::json;

    fn record(name: &str, phase: &str) -> Value {
        json!({
            "apiVersion": keys::API_VERSION,
            "kind": RECORD_KIND,
            "metadata": { "name": name },
            "spec": { "request": "r1" },
            "status": { "phase": phase, "startedRequest": "r1", "finishedRequest": "r1" },
        })
    }

    async fn watch(phase: &str) -> Result<Reconciled> {
        let api = FakeApi::new([record("rec", phase)]);
        let client = api.client();
        let records = open_records(&client).await.unwrap();
        watch_activation_progress(&records, "rec", "r1").await
    }

    /// A record that is already Active, as when `kix deploy --operator`
    /// submits the build already deployed, is not the answer until the
    /// operator has started and finished the request.
    #[tokio::test(start_paused = true)]
    async fn the_watch_waits_for_its_own_request() {
        let mut active = record("rec", "Active");
        active["status"]["startedRequest"] = json!("r0");
        active["status"]["finishedRequest"] = json!("r0");
        let api = FakeApi::new([active]);
        api.after_get("rec", |rec| {
            rec["status"]["startedRequest"] = json!("r1");
            rec["status"]["phase"] = json!("Active");
        });
        let records = open_records(&api.client()).await.unwrap();
        let watched =
            tokio::spawn(async move { watch_activation_progress(&records, "rec", "r1").await });
        // Started but not finished: the watch keeps polling.
        tokio::time::sleep(Duration::from_secs(3)).await;
        assert!(!watched.is_finished());
        api.after_get("rec", |rec| {
            rec["status"]["finishedRequest"] = json!("r1");
            rec["status"]["phase"] = json!("Degraded");
        });
        assert_eq!(watched.await.unwrap().unwrap(), Reconciled::Degraded);
    }

    /// A request the operator could not finish on the current record ends
    /// the watch with the operator's reason. A failure recorded for an
    /// earlier request is not this request's answer.
    #[tokio::test(start_paused = true)]
    async fn a_failed_request_on_the_current_record_is_the_answer() {
        let mut active = record("rec", "Active");
        active["status"]["finishedRequest"] = json!("r0");
        active["status"]["failedRequest"] = json!({ "request": "r0", "reason": "old" });
        let api = FakeApi::new([active]);
        let records = open_records(&api.client()).await.unwrap();
        let watched =
            tokio::spawn(async move { watch_activation_progress(&records, "rec", "r1").await });
        tokio::time::sleep(Duration::from_secs(3)).await;
        assert!(!watched.is_finished());
        api.after_get("rec", |rec| {
            rec["status"]["failedRequest"] =
                json!({ "request": "r1", "reason": "the Kix operator could not deploy this build again" });
        });
        let err = watched.await.unwrap().unwrap_err().to_string();
        assert_eq!(
            err,
            "Operator reconciliation failed for 'rec': the Kix operator could not deploy this build again"
        );
    }

    /// A command refuses before it writes a request when the operator has
    /// not published that it handles requests, and goes on once it has.
    #[tokio::test]
    async fn an_operator_that_does_not_take_requests_is_refused_up_front() {
        let crd = |annotations: Value| {
            json!({
                "apiVersion": "apiextensions.k8s.io/v1",
                "kind": "CustomResourceDefinition",
                "metadata": { "name": keys::ACTIVATIONS_CRD, "annotations": annotations },
            })
        };
        let old = FakeApi::new([crd(json!({}))]);
        assert!(require_features(&old.client()).await.is_err());
        assert!(
            !old.requests().iter().any(|r| r.starts_with("PATCH")),
            "{:?}",
            old.requests()
        );
        // An operator that takes requests but not the deploy lock is refused.
        let unlocked = FakeApi::new([crd(json!({ (keys::OPERATOR_FEATURES): "requests" }))]);
        let err = require_features(&unlocked.client()).await.unwrap_err();
        assert!(err.to_string().contains("older than Kix"), "{err}");
        // An operator that takes the lock but keeps no revisions is refused.
        let without_revisions = FakeApi::new([crd(
            json!({ (keys::OPERATOR_FEATURES): "requests,head-lock" }),
        )]);
        let err = require_features(&without_revisions.client())
            .await
            .unwrap_err();
        assert!(err.to_string().contains("`revisions`"), "{err}");
        let new = FakeApi::new([crd(
            json!({ (keys::OPERATOR_FEATURES): "requests,head-lock,revisions" }),
        )]);
        assert!(require_features(&new.client()).await.is_ok());
    }

    /// A command that changes a Kix cluster refuses while a record of it
    /// that is current, queued, or deploying is driven by an operator that
    /// keeps no revisions, and says to upgrade the operator first. The lock
    /// refuses too, before it writes anything. A Kix cluster whose records
    /// the operator does not drive passes beside the same operator, and so
    /// does any cluster once the operator announces revisions. An operator
    /// that publishes nothing is refused the same way.
    #[tokio::test]
    async fn an_older_operator_is_refused_for_the_records_it_drives() {
        let crd = |features: Option<&str>| {
            let mut annotations = json!({});
            if let Some(features) = features {
                annotations[keys::OPERATOR_FEATURES] = json!(features);
            }
            json!({
                "apiVersion": "apiextensions.k8s.io/v1",
                "kind": "CustomResourceDefinition",
                "metadata": { "name": keys::ACTIVATIONS_CRD, "annotations": annotations },
            })
        };
        let record = |cluster: &str, driven: bool| {
            let mut spec = json!({ "cluster": cluster });
            if driven {
                spec["source"] = json!("/nix/store/x");
            }
            json!({
                "apiVersion": keys::API_VERSION,
                "kind": "Activation",
                "metadata": {
                    "name": format!("{cluster}-1"),
                    "labels": { "app.kubernetes.io/managed-by": "kix", (keys::CLUSTER_LABEL): cluster },
                },
                "spec": spec,
                "status": { "phase": "Active" },
            })
        };
        for features in [Some("requests,head-lock"), None] {
            let old = FakeApi::new([crd(features), record("a", true), record("b", false)]);
            let err = refuse_older_operator(&old.client(), "a").await.unwrap_err();
            let text = err.to_string();
            assert!(text.starts_with("[K9557]"), "{text}");
            assert!(text.contains("a-1"), "{text}");
            assert!(text.contains("upgrade it to Kix"), "{text}");
            assert!(text.contains("kix deploy a --operator-removed"), "{text}");
            assert!(refuse_older_operator(&old.client(), "b").await.is_ok());
            let before = old.requests().len();
            assert!(
                super::super::lock::take(
                    &old.client(),
                    "a",
                    "kix deploy",
                    kix::cluster::head::Purpose::Deploy,
                    None,
                    None,
                )
                .await
                .is_err()
            );
            assert!(
                old.requests()[before..]
                    .iter()
                    .all(|r| r.starts_with("GET")),
                "{:?}",
                old.requests()
            );
            assert!(old.object(kix::cluster::head::KIND, "a").is_none());
        }
        let new = FakeApi::new([crd(Some("requests,head-lock,revisions")), record("a", true)]);
        assert!(refuse_older_operator(&new.client(), "a").await.is_ok());
        assert!(
            refuse_older_operator(&FakeApi::new([]).client(), "a")
                .await
                .is_ok()
        );
    }

    /// Verify that operator mode requires API discovery and rejects unmigrated clusters.
    #[tokio::test]
    async fn operator_mode_opens_records_only_through_discovery() {
        let api = FakeApi::new([]);
        api.fail_next("/apis", 1, 500);
        assert!(open_records(&api.client()).await.is_err());
        assert!(open_records(&api.client()).await.is_ok());

        let unmigrated = FakeApi::new([]);
        unmigrated.serve_retired_records();
        let Err(err) = open_records(&unmigrated.client()).await else {
            panic!("an unmigrated cluster's records were opened");
        };
        assert!(err.to_string().contains("kix migrate domain"), "{err}");
    }

    /// Verify that a `Degraded` record is distinguished from `Active` so the CLI can exit non-zero.
    #[tokio::test]
    async fn a_degraded_record_is_not_reported_as_active() {
        assert_eq!(watch("Active").await.unwrap(), Reconciled::Active);
        assert_eq!(watch("Degraded").await.unwrap(), Reconciled::Degraded);
        assert!(watch("Failed").await.is_err());
    }

    /// Verify that [`Progress::lines`] emits the reconciling banner and each completed wave once.
    #[test]
    fn the_watch_prints_each_step_once() {
        use kix::cluster::activation::{WaveRecord, WaveStatus};
        let wave = |status| WaveRecord {
            wave_index: 0,
            status,
            resource_count: 3,
            applied: 2,
            failed: 1,
        };
        let mut act = Record {
            phase: PHASE_DEPLOYING.into(),
            total_waves: 2,
            ..Default::default()
        };
        let mut progress = Progress::default();
        assert_eq!(
            progress.lines(&act),
            vec!["  • Operator is reconciling (2 waves)...".to_string()]
        );
        act.waves = vec![wave(WaveStatus::Complete), wave(WaveStatus::Pending)];
        assert_eq!(
            progress.lines(&act),
            vec!["  ✓ Wave 1: Complete (2/3 applied, 1 failed)".to_string()]
        );
        act.waves[1] = wave(WaveStatus::Failed);
        assert_eq!(
            progress.lines(&act),
            vec!["  ✗ Wave 2: Failed (2/3 applied, 1 failed)".to_string()]
        );
        assert!(progress.lines(&act).is_empty());

        // An attempt that stopped is reported once, and the waves of the
        // next attempt are reported from the first.
        act.failed_attempts = 1;
        act.failure_reason = Some("Secret/db@app: cannot decrypt SOPS file db.yaml\n  more".into());
        assert_eq!(
            progress.lines(&act),
            vec![
                "  ✗ Attempt 1 failed. The Kix operator will retry in 30 seconds.".to_string(),
                "    Secret/db@app: cannot decrypt SOPS file db.yaml".to_string(),
            ]
        );
        assert!(progress.lines(&act).is_empty());
        act.waves = vec![];
        assert!(progress.lines(&act).is_empty());
        act.waves = vec![wave(WaveStatus::Complete)];
        assert_eq!(
            progress.lines(&act),
            vec!["  ✓ Wave 1: Complete (2/3 applied, 1 failed)".to_string()]
        );
    }

    /// An attempt that failed before the deploy began leaves the record
    /// Queued, and the watch reports it as it reports one on a Deploying
    /// record. A count left on a current record is not reported.
    #[test]
    fn the_watch_reports_an_attempt_on_a_queued_record() {
        let mut act = Record {
            phase: PHASE_QUEUED.into(),
            failed_attempts: 1,
            failure_reason: Some("cannot read the build at /nix/store/x".into()),
            ..Default::default()
        };
        assert_eq!(
            Progress::default().lines(&act),
            vec![
                "  ✗ Attempt 1 failed. The Kix operator will retry in 30 seconds.".to_string(),
                "    cannot read the build at /nix/store/x".to_string(),
            ]
        );
        act.phase = PHASE_ACTIVE.into();
        assert!(Progress::default().lines(&act).is_empty());
    }

    /// Verify that a record deleted while watching returns an error naming the record.
    #[tokio::test]
    async fn a_record_that_vanishes_is_named() {
        let api = FakeApi::new([]);
        let records = open_records(&api.client()).await.unwrap();
        let err = watch_activation_progress(&records, "rec", "r1")
            .await
            .unwrap_err()
            .to_string();
        assert_eq!(err, "Activation 'rec' no longer exists");
    }

    /// Verify that a `Failed` record surfaces `status.failure.reason` in the returned error.
    #[tokio::test]
    async fn a_failed_record_reports_why() {
        let mut failed = record("rec", "Failed");
        failed["status"]["failure"] =
            json!({ "reason": "cancelled", "at": "2026-10-09T00:00:00Z" });
        let api = FakeApi::new([failed]);
        let records = open_records(&api.client()).await.unwrap();
        let err = watch_activation_progress(&records, "rec", "r1")
            .await
            .unwrap_err()
            .to_string();
        assert!(err.ends_with("'rec': cancelled"), "{err}");
    }

    /// `kix deploy --operator` holds no deploy lock, so the record it
    /// submits names no revisions and has no package index, and it creates
    /// no revisions. The operator writes the map when it deploys.
    #[tokio::test]
    async fn submitting_a_record_writes_no_revisions_and_no_index() {
        let api = FakeApi::new([]);
        let client = api.client();
        let records = open_records(&client).await.unwrap();
        apply_activation(
            &records,
            "rec",
            "c",
            "/nix/store/x",
            Some("h"),
            None,
            Some(&json!({ "spec": {
                "instances": { "app": { "web": "web-1" } },
                "consumers": { "acme": { "sha256": "aa" } },
            } })),
            Some(&json!({ "source": {} })),
            &Default::default(),
        )
        .await
        .unwrap();
        let record = api.object(RECORD_KIND, "rec").unwrap();
        // The record holds the build's `spec` and names its source.
        assert_eq!(record["spec"]["consumers"]["acme"]["sha256"], "aa");
        assert_eq!(record["spec"]["instances"]["app"]["web"], "web-1");
        assert_eq!(record["spec"]["source"]["path"], "/nix/store/x");
        let status = record["status"].clone();
        assert!(status.get("revisions").is_none(), "{status}");
        assert!(status.get(keys::PACKAGE_INDEX_FIELD).is_none(), "{status}");
        assert!(api.names(kix::cluster::revision::KIND).is_empty());
    }

    /// A handoff that accepted replaces that delete data lists their
    /// objects on the record, and a later handoff of the same record that
    /// accepts none takes the list away, so an old acceptance never covers a
    /// new plan.
    #[tokio::test]
    async fn a_handoff_lists_the_accepted_replaces_only_while_it_accepts_them() {
        use kix::cluster::activation::accepted_replaces;
        use kix::manifest::types::ResourceId;
        use std::collections::BTreeSet;
        let api = FakeApi::new([]);
        let client = api.client();
        let records = open_records(&client).await.unwrap();
        let submit = |accepted: BTreeSet<ResourceId>| {
            let records = &records;
            async move {
                apply_activation(
                    records,
                    "rec",
                    "c",
                    "/nix/store/x",
                    Some("h"),
                    None,
                    None,
                    None,
                    &accepted,
                )
                .await
                .unwrap();
            }
        };
        let read = || serde_json::from_value(api.object(RECORD_KIND, "rec").unwrap()).unwrap();
        let store: BTreeSet<ResourceId> =
            [ResourceId::new("", "PersistentVolumeClaim", "app", "store")].into();
        submit(store.clone()).await;
        assert_eq!(accepted_replaces(&read()), store);
        submit(BTreeSet::new()).await;
        assert!(accepted_replaces(&read()).is_empty());

        // A list someone added by hand goes too.
        api.track_owners();
        api.update_as("kubectl-edit", None, RECORD_KIND, "rec", |o| {
            o["metadata"]["annotations"][keys::ACCEPTED_REPLACES] =
                json!(serde_json::to_string(&store).unwrap());
        });
        assert_eq!(accepted_replaces(&read()), store);
        submit(BTreeSet::new()).await;
        assert!(accepted_replaces(&read()).is_empty());
    }
}
