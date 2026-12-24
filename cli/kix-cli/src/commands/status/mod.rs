//! `kix status`: is what Kix deployed present, unchanged, and ready?
//!
//! [`kix::cluster::observe`] reads the cluster once. This module selects the
//! checks, builds the [`StatusDocument`], and prints it.

mod document;
#[cfg(test)]
mod tests;
mod text;

use std::collections::BTreeMap;

use miette::{IntoDiagnostic, Result, miette};

use crate::cli::StatusArgs;
use crate::exit::Exit;
use crate::output::{self, CommandResponse};
use kix::cluster::activation::{PinnedInterface, Record, Records, RecordsError};
use kix::cluster::binding::{self, Target};
use kix::cluster::discovery;
use kix::cluster::errors::{api_error, forbidden};
use kix::cluster::head::{self, LockView};
use kix::cluster::kubernetes_version::{self, LiveVersion};
use kix::cluster::observe::{self, Observation, ObserveScope};
use kix::cluster::saved::SavedObjects;

use super::CommandContext;

pub use document::StatusDocument;

/// What `kix status` prints: the document, and how much of it the text
/// form shows.
#[derive(serde::Serialize, schemars::JsonSchema)]
#[serde(transparent)]
pub struct StatusResponse {
    doc: StatusDocument,
    #[serde(skip)]
    #[schemars(skip)]
    detail: text::Detail,
}

impl CommandResponse for StatusResponse {
    fn text(&self) -> String {
        text::render(&self.doc, self.detail, &age)
    }
}

pub fn run(args: &StatusArgs, ctx: &mut CommandContext) -> Result<Exit> {
    let checks = document::selected(&args.checks);
    let global = ctx.global.clone();
    let saved = match args.from_objects.as_slice() {
        [] => None,
        paths => Some(SavedObjects::read(paths).map_err(|e| miette!("{e}"))?),
    };
    // A person types the cluster's key in flake.nix. Its deploy records
    // carry its name, which differs when the definition sets one. Saved
    // objects are read without the project, so there the name is the one
    // the records carry.
    let cluster = match (args.cluster.as_deref(), &saved) {
        (Some(arg), Some(_)) => Some(arg.to_string()),
        (Some(arg), None) => Some(ctx.cluster_identity_after(
            arg,
            super::Lookup::ReadOnly,
            || crate::dispatch::prepare_evaluation(&global, Some(arg)),
        )?),
        (None, _) => None,
    };
    let session = ctx.session();
    let source = match &saved {
        Some(saved) => Source::Saved(saved),
        None => Source::Live(&session),
    };
    let (observation, kubernetes, notes, locks) = ctx
        .runtime()?
        .block_on(read_cluster(cluster.as_deref(), source))?;
    let mut doc = document::build(
        &observation,
        kubernetes,
        &notes,
        &checks,
        args.package.as_deref(),
    )
    .map_err(|e| miette!("{e}"))?;
    doc.set_locks(&locks);
    let detail = if global.quiet {
        text::Detail::Problems
    } else if global.verbose > 0 {
        text::Detail::Everything
    } else {
        text::Detail::Packages
    };
    let exit = doc.exit();
    output::result(&StatusResponse { doc, detail })?;
    Ok(exit)
}

/// Where `kix status` reads the cluster's objects.
#[derive(Clone, Copy)]
enum Source<'a> {
    /// The live cluster of the kubeconfig's context.
    Live(&'a kix::cluster::session::LazySession),
    /// Objects saved from a cluster (`--from-objects`). Reading them makes
    /// no network call.
    Saved(&'a SavedObjects),
}

/// Read the deploy records and Kix's objects, the Kubernetes cluster's ID
/// and version, the platform interface warnings of each Kix cluster, and
/// the run that holds each one's deploy lock.
async fn read_cluster(
    cluster: Option<&str>,
    source: Source<'_>,
) -> Result<(
    Observation,
    document::Kubernetes,
    BTreeMap<String, Vec<String>>,
    BTreeMap<String, LockView>,
)> {
    let spinner = output::spinner("Reading the cluster...");
    let (client, connection) = match source {
        Source::Live(session) => {
            let session = session.get().await.into_diagnostic()?;
            (session.client().clone(), Some(session.connection().clone()))
        }
        Source::Saved(saved) => (saved.client(), None),
    };
    // An add-on API that is down hides only its own kinds, so status reads
    // the rest and names it ([`Observation::unavailable`]).
    let discovery = discovery::discover_available(&client)
        .await
        .into_diagnostic()?;
    let (discovery, id) = match source {
        Source::Live(_) => (discovery, KubernetesId::read(&client).await),
        Source::Saved(_) => (discovery.partial(), KubernetesId::saved(&client).await),
    };
    let place = match (source, &connection) {
        (Source::Saved(saved), _) => Place::Saved(saved.sources().join(", ")),
        (Source::Live(_), Some(connection)) => Place::Live(connection.describe()),
        (Source::Live(_), None) => Place::Live(String::new()),
    };
    let opened = Records::open(&client, &discovery).map_err(|e| miette!("{e}"))?;
    let scope = match cluster {
        Some(name) => ObserveScope::Cluster(name),
        None => ObserveScope::All,
    };
    let observation = observe::observe(&client, &discovery, &opened, scope)
        .await
        .into_diagnostic()?;
    if observation.clusters.is_empty() {
        if let Some(sp) = &spinner {
            sp.finish_and_clear();
        }
        let deployed: Vec<String> = match opened.records() {
            Some(records) => records
                .all_current()
                .await
                .into_diagnostic()?
                .into_keys()
                .collect(),
            None => Vec::new(),
        };
        return Err(no_deploy(cluster, &deployed, &place));
    }
    let mut locks = BTreeMap::new();
    for view in &observation.clusters {
        if let Some(lock) = read_lock(&client, &view.cluster).await {
            locks.insert(view.cluster.clone(), lock);
        }
    }
    let mut notes = BTreeMap::new();
    if let Some(records) = opened.records() {
        for view in &observation.clusters {
            let mut cluster_notes = interface_notes(records, &view.cluster, &view.record).await?;
            cluster_notes.extend(
                observation
                    .problems
                    .iter()
                    .filter(|p| p.cluster().is_none_or(|c| c == view.cluster))
                    .map(|p| format!("{p}. Showing the objects Kix could read.")),
            );
            notes.insert(view.cluster.clone(), cluster_notes);
        }
    }
    if let Some(sp) = &spinner {
        sp.finish_and_clear();
    }
    for note in id.unread_notes() {
        crate::esay!("{note}");
    }
    let target = connection.as_ref().map(Target::from);
    let kubernetes = document::Kubernetes {
        context: target.as_ref().and_then(|t| t.context.clone()),
        server: target.as_ref().and_then(|t| t.server.clone()),
        uid: id.uid,
        version: id.version,
        from_objects: match source {
            Source::Saved(saved) => saved.sources().to_vec(),
            Source::Live(_) => Vec::new(),
        },
    };
    Ok((observation, kubernetes, notes, locks))
}

/// Return the run that holds the deploy lock of Kix cluster `cluster`, as of
/// now by this machine's clock, or `None` when none does. A lock that cannot
/// be read, as for an account that may not read it, is left out.
async fn read_lock(client: &kube::Client, cluster: &str) -> Option<LockView> {
    match head::read(client, cluster).await {
        Ok(found) => found
            .as_ref()
            .and_then(|h| h.lock())
            .map(|l| LockView::of(l, chrono::Utc::now())),
        Err(e) => {
            tracing::debug!(cluster, error = %e, "could not read the deploy lock");
            None
        }
    }
}

/// Where `kix status` looked, as its errors name it.
enum Place {
    /// A live cluster, as its connection describes it.
    Live(String),
    /// Saved objects, by the paths given.
    Saved(String),
}

/// Return the error for a Kix cluster with no current deploy here, or for a
/// Kubernetes cluster where no Kix cluster has one.
fn no_deploy(cluster: Option<&str>, deployed: &[String], place: &Place) -> miette::Report {
    let connection = match place {
        Place::Live(connection) => connection,
        Place::Saved(paths) => return no_saved_deploy(cluster, deployed, paths),
    };
    match cluster {
        Some(cluster) if deployed.is_empty() => miette!(
            "Kix cluster '{cluster}' has no current deploy on the Kubernetes cluster of {connection}, \
             and no other Kix cluster has one there.\n\
             Next: run `kix deploy {cluster}`, or pass --context <name> to read another Kubernetes cluster."
        ),
        Some(cluster) => miette!(
            "Kix cluster '{cluster}' has no current deploy on the Kubernetes cluster of {connection}. \
             Kix clusters with a deploy there: {}.\n\
             Next: run `kix status` with one of those names, or pass --context <name> to read another Kubernetes cluster.",
            deployed.join(", ")
        ),
        None => miette!(
            "No Kix cluster has a current deploy on the Kubernetes cluster of {connection}.\n\
             Next: run `kix deploy <cluster>`, or pass --context <name> to read another Kubernetes cluster."
        ),
    }
}

/// Return the error for saved objects in `paths` that hold no current
/// deploy of Kix cluster `cluster`, or none of any Kix cluster.
fn no_saved_deploy(cluster: Option<&str>, deployed: &[String], paths: &str) -> miette::Report {
    let group = kix::manifest::keys::GROUP;
    let hold = format!(
        "Next: check that the saved objects hold the cluster's Activation, ActivationHead, \
         PackageInstanceRevision, and PackageInstance objects. \
         `kubectl get activations.{group},activationheads.{group},packageinstancerevisions.{group},packageinstances.{group} -A --show-managed-fields -o json` \
         lists them."
    );
    match cluster {
        Some(cluster) if deployed.is_empty() => miette!(
            "Kix cluster '{cluster}' has no current deploy in the saved objects ({paths}), \
             and no other Kix cluster has one there.\n{hold}"
        ),
        Some(cluster) => miette!(
            "Kix cluster '{cluster}' has no current deploy in the saved objects ({paths}). \
             Kix clusters with a deploy there: {}.\n\
             Next: run `kix status` with one of those names, as its deploy records name it.",
            deployed.join(", ")
        ),
        None => {
            miette!("No Kix cluster has a current deploy in the saved objects ({paths}).\n{hold}")
        }
    }
}

/// Return how long ago the RFC 3339 time `at` was, such as `2d3h ago`, or
/// `at` itself when it does not parse.
fn age(at: &str) -> String {
    match chrono::DateTime::parse_from_rfc3339(at) {
        Ok(t) => format!(
            "{} ago",
            format_duration(chrono::Utc::now().signed_duration_since(t))
        ),
        Err(_) => at.to_string(),
    }
}

/// Return a warning line for each upstream platform interface whose live digest
/// differs from what `active` was built against.
async fn interface_notes(records: &Records, cluster: &str, active: &Record) -> Result<Vec<String>> {
    let mut notes = vec![];
    for (platform, pinned) in &active.interfaces {
        let live = records.active(platform).await;
        notes.extend(interface_note(cluster, platform, pinned, live)?);
    }
    Ok(notes)
}

/// Compare a single pinned upstream interface against the platform's live
/// `Activation` record.
///
/// Reports HTTP 403 as a note rather than an error so the consumer cluster's
/// own status can still be displayed.
fn interface_note(
    cluster: &str,
    platform: &str,
    pinned: &PinnedInterface,
    live: Result<Option<Record>, RecordsError>,
) -> Result<Option<String>> {
    let live = match live {
        Ok(live) => live,
        Err(e) if e.forbidden() => {
            return Ok(Some(format!(
                "note: cannot verify whether '{cluster}' matches platform '{platform}': this \
                 Kubernetes account is not allowed to read '{platform}'s deploy record (HTTP 403)."
            )));
        }
        Err(e) => return Err(e).into_diagnostic(),
    };
    let Some(live) = live else {
        return Ok(Some(format!(
            "note: cannot verify whether '{cluster}' matches platform '{platform}': '{platform}' \
             has no active deploy on this Kubernetes cluster."
        )));
    };
    if !live.has_build_spec {
        return Ok(Some(format!(
            "note: cannot verify whether '{cluster}' matches platform '{platform}': an older version \
             of Kix wrote '{platform}'s deploy record, without its consumers."
        )));
    }
    Ok(match live.published_interfaces.get(&pinned.consumer) {
        None => Some(format!(
            "warning: platform '{platform}' no longer publishes an interface for consumer '{consumer}', \
             which '{cluster}' was built with.\n  Next: ask the '{platform}' platform team to restore \
             `consumers.{consumer}`, or update '{cluster}'s `kix.interface` file and redeploy '{cluster}'.",
            consumer = pinned.consumer
        )),
        Some(sha256) if *sha256 != pinned.sha256 => Some(format!(
            "warning: '{cluster}' was built with a different interface file than platform '{platform}' \
             is running now.\n  Next: {}, and run `kix deploy {cluster}`.",
            match &pinned.path {
                Some(path) =>
                    format!("copy '{platform}'s current interface file to `{path}`, commit it"),
                None => format!("update the interface file of '{platform}' that '{cluster}' loads"),
            }
        )),
        Some(_) => None,
    })
}

/// What Kix could read about the Kubernetes cluster: its ID, the UID of its
/// `kube-system` Namespace, which `cluster.kubernetes.uid` names, and the
/// Kubernetes version it runs, which `k8sVersion` names. Each is the value
/// when it could be read, and why not when it could not.
struct KubernetesId {
    uid: Option<String>,
    uid_unread: Option<String>,
    version: Option<String>,
    version_unread: Option<String>,
}

impl KubernetesId {
    async fn read(client: &kube::Client) -> KubernetesId {
        KubernetesId::of(
            binding::live_uid(client).await,
            kubernetes_version::live_version(client).await,
        )
    }

    /// Read the ID from saved objects, which hold the `kube-system`
    /// Namespace when they were saved with it. They never say the
    /// Kubernetes version, so its absence gives no note.
    async fn saved(client: &kube::Client) -> KubernetesId {
        let (uid, uid_unread) = match binding::live_uid(client).await {
            Ok(uid) => (Some(uid), None),
            Err(kube::Error::Api(status)) if status.code == 404 => (
                None,
                Some("not read: the saved objects hold no kube-system Namespace".to_string()),
            ),
            Err(e) => (None, Some(format!("not read: {}", api_error(&e)))),
        };
        KubernetesId {
            uid,
            uid_unread,
            version: None,
            version_unread: None,
        }
    }

    fn of(
        uid: Result<String, kube::Error>,
        version: Result<LiveVersion, kubernetes_version::ReadError>,
    ) -> KubernetesId {
        let (uid, uid_unread) = match uid {
            Ok(uid) => (Some(uid), None),
            Err(e) if forbidden(&e) => (
                None,
                Some("not readable with this account (get on namespaces)".to_string()),
            ),
            Err(e) => (None, Some(format!("not read: {}", api_error(&e)))),
        };
        let (version, version_unread) = match version {
            Ok(live) => (Some(live.git_version), None),
            Err(e) => (None, Some(format!("not read: {e}"))),
        };
        KubernetesId {
            uid,
            uid_unread,
            version,
            version_unread,
        }
    }

    /// Return a note for each value Kix could not read.
    fn unread_notes(&self) -> Vec<String> {
        let mut notes = Vec::new();
        if let Some(why) = &self.uid_unread {
            notes.push(format!("note: Kubernetes cluster ID {why}"));
        }
        if let Some(why) = &self.version_unread {
            notes.push(format!("note: Kubernetes version {why}"));
        }
        notes
    }
}

/// Format a chrono::Duration as a human-readable age string.
fn format_duration(d: chrono::Duration) -> String {
    let total_seconds = d.num_seconds();
    if total_seconds < 0 {
        return "0s".into();
    }

    let days = total_seconds / 86400;
    let hours = (total_seconds % 86400) / 3600;
    let minutes = (total_seconds % 3600) / 60;

    if days > 0 {
        format!("{}d{}h", days, hours)
    } else if hours > 0 {
        format!("{}h{}m", hours, minutes)
    } else if minutes > 0 {
        format!("{}m", minutes)
    } else {
        format!("{}s", total_seconds)
    }
}
