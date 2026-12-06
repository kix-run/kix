//! The Kubernetes version a build was checked against.
//!
//! A cluster definition may set `k8sVersion`, and the build checks every
//! package's `meta.k8s.minVersion` and `maxVersion` against it. The build
//! carries the value in `kix-packages.json`
//! ([`StoreGraph::kubernetes_version`]). [`check`] compares it with the
//! version the API server reports at `/version`, as precisely as the
//! definition writes it: `"1.31"` matches any 1.31.x, `"1.31.4"` matches only
//! 1.31.4. A vendor suffix on either side (`v1.31.4+k3s1`,
//! `v1.31.2-gke.1209000`) is ignored.
//!
//! [`check`] runs beside [`binding::check`] in deploy, plan, and the
//! operator's Queued branch, after the command connects and before it reads
//! or writes anything else. A rollback goes ahead on a mismatch and prints
//! [`note`], because a Kubernetes upgrade must not block a rollback during
//! an incident. The operator keeps repairing an Active record on a mismatch
//! for the same reason. Read-only commands such as `kix diff` do not check.
//! A definition that leaves `k8sVersion` unset is not checked and gets no
//! message.
//!
//! [`StoreGraph::kubernetes_version`]: crate::eval::store_graph::StoreGraph::kubernetes_version
//! [`binding::check`]: super::binding::check
//!
//! The module also owns the oldest Kubernetes Kix runs against
//! ([`MINIMUM`]). [`require_supported`] refuses an older server when the
//! session connects, and discovery refuses a server that does not serve
//! the aggregated discovery document. Both refuse with [`Unsupported`].

use std::fmt;

use kube::client::Client;
use serde::Deserialize;
use thiserror::Error;

use super::binding::Connection;
use super::errors::api_error;

/// The oldest Kubernetes version Kix runs against, as `(major, minor)`. Kix
/// reads the resource types a cluster serves from the aggregated discovery
/// document only, which every Kubernetes from 1.30 serves.
/// The library refuses a cluster whose `k8sVersion` is older, with the same
/// id (`minimum` in `kix/lib/core/kubernetes.nix`).
pub const MINIMUM: (u64, u64) = (1, 30);

/// Why Kix does not run against the API server a command connected to.
#[derive(Error, Debug, Clone, PartialEq, Eq)]
pub enum Unsupported {
    /// `/version` reports a version older than [`MINIMUM`].
    #[error(
        "[K7858] Kix requires Kubernetes {}.{} or newer, but this cluster runs {}. Nothing was changed on the cluster. Upgrade the cluster to Kubernetes {}.{} or newer, or use Kix 0.11 or older",
        MINIMUM.0, MINIMUM.1, .0.git_version, MINIMUM.0, MINIMUM.1
    )]
    Older(LiveVersion),
    /// `/api` or `/apis` answered with the plain document instead of the
    /// aggregated one.
    #[error(
        "[K7858] the Kubernetes API server did not return aggregated API discovery on `{path}` (got `{kind}`), so Kix could not read the cluster's resource types. Kubernetes {}.{} and newer serve this format by default. If this cluster is older, upgrade it to Kubernetes {}.{} or newer (or use Kix 0.11 or older); otherwise, check that any proxy in front of the API server forwards the `Accept` header",
        MINIMUM.0, MINIMUM.1, MINIMUM.0, MINIMUM.1
    )]
    NoAggregatedDiscovery { path: String, kind: String },
}

/// Refuse a server whose `/version` reports a version older than
/// [`MINIMUM`].
pub fn require_supported(live: &LiveVersion) -> Result<(), Unsupported> {
    let part = |i: usize| live.version.0.get(i).copied().unwrap_or(0);
    if (part(0), part(1)) < MINIMUM {
        return Err(Unsupported::Older(live.clone()));
    }
    Ok(())
}

/// The numbers of a Kubernetes version: `[1, 31, 4]` for `v1.31.4+k3s1`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Version(Vec<u64>);

impl Version {
    /// Parse the numbers of `text`: an optional leading `v`, then numbers
    /// separated by dots, up to the `-` or `+` that starts a vendor suffix.
    /// Returns `None` when there is no number before the suffix, a part is
    /// not a number, or every part is zero, which is what a development
    /// build reports (`v0.0.0-master+$Format:%H$`).
    pub fn parse(text: &str) -> Option<Version> {
        let text = text.trim();
        let text = text.strip_prefix(['v', 'V']).unwrap_or(text);
        let core = text.split(['-', '+']).next().unwrap_or("");
        if core.is_empty() {
            return None;
        }
        let parts = core
            .split('.')
            .map(|part| part.parse::<u64>().ok())
            .collect::<Option<Vec<u64>>>()?;
        if parts.iter().all(|&n| n == 0) {
            return None;
        }
        Some(Version(parts))
    }

    /// Return whether `live` is this version, compared over the parts this
    /// version writes. When `live` is known less precisely than this version
    /// (the server reported only `major` and `minor`), the comparison stops
    /// at the parts it knows.
    pub fn accepts(&self, live: &Version) -> bool {
        let n = self.0.len().min(live.0.len());
        self.0[..n] == live.0[..n]
    }

    /// Return `live` written with as many parts as this version, which is
    /// the value to set in the definition.
    pub fn suggest(&self, live: &Version) -> String {
        let n = self.0.len().min(live.0.len());
        Version(live.0[..n].to_vec()).to_string()
    }
}

impl fmt::Display for Version {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let parts: Vec<String> = self.0.iter().map(u64::to_string).collect();
        f.write_str(&parts.join("."))
    }
}

/// What the API server reports at `/version`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LiveVersion {
    /// `gitVersion` as reported, such as `v1.31.4+k3s1`.
    pub git_version: String,
    /// The numbers of `gitVersion`, or of `major` and `minor` (a trailing
    /// `+` on `minor` removed, as EKS and GKE write it) when `gitVersion`
    /// does not parse or is all zeros.
    pub version: Version,
}

/// The fields of `/version` the check reads. The server sends more, and a
/// field it leaves out reads as empty.
#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct VersionInfo {
    #[serde(default)]
    pub(super) git_version: String,
    #[serde(default)]
    major: String,
    #[serde(default)]
    minor: String,
}

/// Why the live version could not be read.
#[derive(Error, Debug)]
pub enum ReadError {
    /// The request failed.
    #[error("{}", api_error(.0))]
    Api(#[source] kube::Error),
    /// The server answered, and no field held a version.
    #[error(
        "the API server answered, but its gitVersion \"{git_version}\", major \"{major}\", \
         and minor \"{minor}\" fields do not contain a version Kix can read"
    )]
    Unparsed {
        git_version: String,
        major: String,
        minor: String,
    },
}

/// Return the Kubernetes version the API server behind `client` reports.
pub async fn live_version(client: &Client) -> Result<LiveVersion, ReadError> {
    let request = http::Request::builder()
        .uri("/version")
        .body(Vec::new())
        .map_err(|e| ReadError::Api(kube::Error::HttpError(e)))?;
    let info: VersionInfo = client.request(request).await.map_err(ReadError::Api)?;
    LiveVersion::of(info)
}

impl LiveVersion {
    /// Read the version from what `/version` answered.
    pub(super) fn of(info: VersionInfo) -> Result<LiveVersion, ReadError> {
        let version = Version::parse(&info.git_version).or_else(|| {
            let minor = info.minor.trim_end_matches('+');
            Version::parse(&format!("{}.{minor}", info.major))
        });
        match version {
            Some(version) => Ok(LiveVersion {
                git_version: info.git_version,
                version,
            }),
            None => Err(ReadError::Unparsed {
                git_version: info.git_version,
                major: info.major,
                minor: info.minor,
            }),
        }
    }
}

/// Why a build may not be applied to the Kubernetes cluster a command
/// connected to. Every message says that nothing was applied.
#[derive(Error, Debug)]
pub enum VersionError {
    /// The cluster runs a version the definition does not name.
    #[error("{}", self.render())]
    Mismatch {
        cluster: String,
        declared: String,
        live: LiveVersion,
        /// The live version written as precisely as `declared`.
        suggested: String,
        connection: Connection,
    },

    /// The cluster runs a version the platform's interface file does not
    /// name. The definition sets no `k8sVersion` of its own.
    #[error("{}", self.render())]
    MismatchInherited {
        cluster: String,
        declared: String,
        live: LiveVersion,
        /// The live version written as precisely as `declared`.
        suggested: String,
        /// The platform whose interface file supplied `declared`.
        platform: String,
        connection: Connection,
    },

    /// Reading `/version` failed.
    #[error("{}", self.render())]
    Read {
        cluster: String,
        declared: String,
        connection: Connection,
        #[source]
        source: ReadError,
    },
}

/// Refuse the build of Kix cluster `cluster`, whose definition sets
/// `k8sVersion = declared` (`None` when unset), unless the cluster behind
/// `client` runs that version. `platform` names the platform whose interface
/// file supplied the value through `kix.interface`, or is `None` when the
/// definition writes it, which decides which fix the refusal gives. An unset
/// version passes without a request.
pub async fn check(
    client: &Client,
    connection: &Connection,
    cluster: &str,
    declared: Option<&str>,
    platform: Option<&str>,
) -> Result<(), VersionError> {
    let Some(declared) = declared else {
        return Ok(());
    };
    // The definition's option type admits only strings this parses, so an
    // index that holds something else was edited by hand.
    let Some(wanted) = Version::parse(declared) else {
        return Ok(());
    };
    let live = live_version(client)
        .await
        .map_err(|source| VersionError::Read {
            cluster: cluster.to_string(),
            declared: declared.to_string(),
            connection: connection.clone(),
            source,
        })?;
    if wanted.accepts(&live.version) {
        return Ok(());
    }
    let suggested = wanted.suggest(&live.version);
    Err(match platform {
        Some(platform) => VersionError::MismatchInherited {
            cluster: cluster.to_string(),
            declared: declared.to_string(),
            suggested,
            live,
            platform: platform.to_string(),
            connection: connection.clone(),
        },
        None => VersionError::Mismatch {
            cluster: cluster.to_string(),
            declared: declared.to_string(),
            suggested,
            live,
            connection: connection.clone(),
        },
    })
}

impl VersionError {
    /// Return the message: what Kix refused, that nothing changed, why, and
    /// what to do next.
    fn render(&self) -> String {
        const WHY: &str =
            "Package version checks (`meta.k8s.minVersion` and `maxVersion`) ran against";
        match self {
            VersionError::Mismatch {
                cluster,
                declared,
                live,
                suggested,
                connection,
            } => {
                let live = &live.git_version;
                match connection {
                    Connection::InCluster => format!(
                        "Kubernetes version mismatch for cluster '{cluster}'\n  \
                         Nothing was applied to the cluster.\n\n  \
                         `k8sVersion` in '{cluster}':  {declared}\n  \
                         Live cluster version:         {live}\n\n  \
                         Why:\n    \
                         {WHY} Kubernetes {declared} when '{cluster}' was built, so some packages in this build may not work on {live}.\n\n  \
                         Next:\n    \
                         Set `k8sVersion = \"{suggested}\";` in '{cluster}'s definition, build again, and deploy (if a Kubernetes upgrade is in progress, make this change after the upgrade finishes)."
                    ),
                    Connection::Context { .. } => {
                        let connection = connection.describe();
                        format!(
                            "Kubernetes version mismatch for cluster '{cluster}' on {connection}\n  \
                             Nothing was applied to the cluster.\n\n  \
                             `k8sVersion` in '{cluster}':  {declared}\n  \
                             Live cluster version:         {live}\n\n  \
                             Why:\n    \
                             {WHY} Kubernetes {declared} when '{cluster}' was built, so some packages in this build may not work on {live}.\n\n  \
                             Next:\n    \
                             - If {connection} is the right cluster, set `k8sVersion = \"{suggested}\";` in '{cluster}'s definition and build again (if a Kubernetes upgrade is in progress, make this change after the upgrade finishes).\n    \
                             - If Kix is connected to the wrong cluster, pass the right `--context` for '{cluster}' and run the command again."
                        )
                    }
                }
            }
            VersionError::MismatchInherited {
                cluster,
                declared,
                live,
                suggested,
                platform,
                connection,
            } => {
                let live = &live.git_version;
                let why = format!(
                    "'{cluster}' sets no `k8sVersion` of its own; it loads '{platform}'s interface file with `kix.interface`, which sets `k8sVersion = \"{declared}\"`. {WHY} {declared} when '{cluster}' was built, so some packages in this build may not work on {live}."
                );
                match connection {
                    Connection::InCluster => format!(
                        "Kubernetes version mismatch for cluster '{cluster}'\n  \
                         Nothing was applied to the cluster.\n\n  \
                         `k8sVersion` from '{platform}' interface:  {declared}\n  \
                         Live cluster version:                      {live}\n\n  \
                         Why:\n    {why}\n\n  \
                         Next (if a Kubernetes upgrade is in progress, wait until it finishes):\n    \
                         - Export a new interface file from '{platform}' for Kubernetes {suggested}, build '{cluster}' against it, and deploy.\n    \
                         - Or set `k8sVersion = \"{suggested}\";` in '{cluster}'s definition to override the interface file, build again, and deploy."
                    ),
                    Connection::Context { .. } => format!(
                        "Kubernetes version mismatch for cluster '{cluster}' on {}\n  \
                         Nothing was applied to the cluster.\n\n  \
                         `k8sVersion` from '{platform}' interface:  {declared}\n  \
                         Live cluster version:                      {live}\n\n  \
                         Why:\n    {why}\n\n  \
                         Next (if a Kubernetes upgrade is in progress, wait until it finishes):\n    \
                         - Export a new interface file from '{platform}' for Kubernetes {suggested} and build '{cluster}' against it.\n    \
                         - Or set `k8sVersion = \"{suggested}\";` in '{cluster}'s definition to override the interface file, then build again.\n    \
                         - If Kix is connected to the wrong cluster, pass the right `--context` for '{cluster}' and run the command again.",
                        connection.describe()
                    ),
                }
            }
            VersionError::Read {
                cluster,
                declared,
                connection,
                source,
            } => {
                let connection = connection.describe();
                format!(
                    "could not read the Kubernetes version from {connection} for cluster '{cluster}'\n  \
                     Nothing was applied to the cluster.\n\n  \
                     Why:\n    \
                     '{cluster}' sets `k8sVersion = \"{declared}\"`, so Kix checks the cluster's version before proceeding:\n    \
                     {source}\n\n  \
                     Next:\n    \
                     Check that the API server on {connection} is reachable and healthy, then run the command again."
                )
            }
        }
    }

    /// Return `true` when the refusal is for a version the cluster does not
    /// run, which a change to the build resolves. A failed read is not one.
    pub fn is_mismatch(&self) -> bool {
        matches!(
            self,
            VersionError::Mismatch { .. } | VersionError::MismatchInherited { .. }
        )
    }
}

/// Return the one line a rollback prints when the target build of `cluster`
/// was made for a version (`declared`, `None` when unset) the cluster behind
/// `client` does not run, and `None` otherwise. A version that cannot be
/// read gives no line either: the rollback goes ahead in every case.
pub async fn note(
    client: &Client,
    connection: &Connection,
    cluster: &str,
    declared: Option<&str>,
) -> Option<String> {
    let declared = declared?;
    let wanted = Version::parse(declared)?;
    let live = live_version(client).await.ok()?;
    if wanted.accepts(&live.version) {
        return None;
    }
    Some(format!(
        "Note: target build was made for Kubernetes {declared}, while {} runs {}; rolling back anyway so recovery is not blocked (after the incident, set `k8sVersion = \"{}\";` in '{cluster}', build, and deploy).",
        connection.describe(),
        live.git_version,
        wanted.suggest(&live.version)
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The library refuses a `k8sVersion` older than the same minimum the
    /// CLI refuses at connect.
    #[test]
    fn the_library_and_the_cli_agree_on_the_minimum() {
        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../kix/lib/core/kubernetes.nix");
        let text = std::fs::read_to_string(&path).unwrap();
        let want = format!("minimum = \"{}.{}\";", MINIMUM.0, MINIMUM.1);
        assert!(text.contains(&want), "{} lacks {want}", path.display());
    }
    use crate::cluster::fake_api::FakeApi;

    fn parts(text: &str) -> Option<Vec<u64>> {
        Version::parse(text).map(|v| v.0)
    }

    /// `gitVersion` as each distribution writes it parses to its numbers.
    #[test]
    fn git_version_forms_parse_to_their_numbers() {
        let cases = [
            ("v1.31.4", vec![1, 31, 4]),             // kind, kubeadm
            ("v1.31.4+k3s1", vec![1, 31, 4]),        // k3s
            ("v1.31.4+rke2r1", vec![1, 31, 4]),      // rke2
            ("v1.31.4-eks-2d5f260", vec![1, 31, 4]), // EKS
            ("v1.31.2-gke.1209000", vec![1, 31, 2]), // GKE
            ("v1.31.3", vec![1, 31, 3]),             // AKS
            ("1.31", vec![1, 31]),                   // a definition's k8sVersion
            ("V1.31.0-rc.1", vec![1, 31, 0]),        // a prerelease
            ("1.31.4", vec![1, 31, 4]),
        ];
        for (text, want) in cases {
            assert_eq!(parts(text), Some(want), "{text}");
        }
        for text in [
            "",
            "v",
            "latest",
            "1.x",
            "v-k3s1",
            "+k3s1",
            "v0.0.0-master+$Format:%H$", // a development build
        ] {
            assert_eq!(parts(text), None, "{text:?}");
        }
    }

    /// A trailing `+` on `minor`, as EKS and GKE report it, is dropped when
    /// `gitVersion` is unusable.
    #[tokio::test]
    async fn major_and_minor_stand_in_when_git_version_does_not_parse() {
        let api = FakeApi::new([]);
        api.serve_version("unknown", "1", "31+");
        let live = live_version(&api.client()).await.unwrap();
        assert_eq!(live.version, Version(vec![1, 31]));
        assert_eq!(live.git_version, "unknown");

        // A development build's gitVersion is all zeros, so major and
        // minor stand in for it too.
        let api = FakeApi::new([]);
        api.serve_version("v0.0.0-master+$Format:%H$", "1", "32");
        let live = live_version(&api.client()).await.unwrap();
        assert_eq!(live.version, Version(vec![1, 32]));

        let api = FakeApi::new([]);
        api.serve_version("", "", "");
        let err = live_version(&api.client()).await.unwrap_err();
        assert!(matches!(err, ReadError::Unparsed { .. }), "{err}");
    }

    /// A declared version is compared only as precisely as it is written.
    #[test]
    fn a_declared_version_is_compared_as_precisely_as_it_is_written() {
        let v = |t: &str| Version::parse(t).unwrap();
        assert!(v("1.31").accepts(&v("v1.31.4+k3s1")));
        assert!(v("1.31").accepts(&v("v1.31.0")));
        assert!(!v("1.31").accepts(&v("v1.32.0")));
        assert!(!v("1.31").accepts(&v("v1.30.9")));
        assert!(v("1.31.4").accepts(&v("v1.31.4-eks-2d5f260")));
        assert!(!v("1.31.4").accepts(&v("v1.31.5")));
        assert!(v("v1.31.2-gke.1209000").accepts(&v("v1.31.2-gke.1300000")));
        assert!(!v("v1.31.2-gke.1209000").accepts(&v("v1.31.3-gke.1209000")));
        // A live version known only to the minor cannot contradict a patch.
        assert!(v("1.31.4").accepts(&v("1.31")));
        assert!(!v("1.31.4").accepts(&v("1.30")));
    }

    /// The suggested value keeps the precision the definition wrote.
    #[test]
    fn the_suggestion_keeps_the_declared_precision() {
        let v = |t: &str| Version::parse(t).unwrap();
        assert_eq!(v("1.30").suggest(&v("v1.31.4+k3s1")), "1.31");
        assert_eq!(v("1.30.2").suggest(&v("v1.31.4+k3s1")), "1.31.4");
        assert_eq!(v("v1.30.2-gke.1").suggest(&v("v1.31.4-gke.2")), "1.31.4");
        assert_eq!(v("1.30.2").suggest(&v("1.31")), "1.31");
    }

    /// A matching cluster passes after the one read of `/version`.
    #[tokio::test]
    async fn a_matching_cluster_passes() {
        let api = FakeApi::new([]);
        api.serve_version("v1.31.4+k3s1", "1", "31");
        let connection = Connection::of_kubeconfig(None, Some("prod"));
        check(&api.client(), &connection, "cluster-a", Some("1.31"), None)
            .await
            .unwrap();
        assert_eq!(api.requests(), vec!["GET /version".to_string()]);
    }

    /// An unset version makes no request and no message.
    #[tokio::test]
    async fn an_unset_version_is_not_checked() {
        let api = FakeApi::new([]);
        let connection = Connection::of_kubeconfig(None, Some("prod"));
        check(&api.client(), &connection, "cluster-a", None, None)
            .await
            .unwrap();
        assert!(api.requests().is_empty(), "{:?}", api.requests());
        assert_eq!(
            note(&api.client(), &Connection::InCluster, "cluster-a", None).await,
            None
        );
        assert!(api.requests().is_empty(), "{:?}", api.requests());
    }

    /// A mismatch is refused with both versions, the context, and the value
    /// to set, written as precisely as the definition wrote it.
    #[tokio::test]
    async fn a_mismatch_is_refused_with_the_value_to_set() {
        let api = FakeApi::new([]);
        api.serve_version("v1.31.4+k3s1", "1", "31");
        let connection = Connection::Context {
            name: Some("prod".to_string()),
            server: Some("https://prod.example:6443".to_string()),
        };
        let err = check(&api.client(), &connection, "cluster-a", Some("1.30"), None)
            .await
            .unwrap_err();
        assert!(matches!(err, VersionError::Mismatch { .. }), "{err}");
        assert!(err.is_mismatch());
        assert_eq!(
            err.to_string(),
            "Kubernetes version mismatch for cluster 'cluster-a' on context prod (https://prod.example:6443)\n  \
             Nothing was applied to the cluster.\n\n  \
             `k8sVersion` in 'cluster-a':  1.30\n  \
             Live cluster version:         v1.31.4+k3s1\n\n  \
             Why:\n    \
             Package version checks (`meta.k8s.minVersion` and `maxVersion`) ran against Kubernetes 1.30 when 'cluster-a' was built, so some packages in this build may not work on v1.31.4+k3s1.\n\n  \
             Next:\n    \
             - If context prod (https://prod.example:6443) is the right cluster, set `k8sVersion = \"1.31\";` in 'cluster-a's definition and build again (if a Kubernetes upgrade is in progress, make this change after the upgrade finishes).\n    \
             - If Kix is connected to the wrong cluster, pass the right `--context` for 'cluster-a' and run the command again."
        );

        let err = check(
            &api.client(),
            &Connection::InCluster,
            "cluster-a",
            Some("1.30.2"),
            None,
        )
        .await
        .unwrap_err()
        .to_string();
        assert!(
            err.starts_with(
                "Kubernetes version mismatch for cluster 'cluster-a'\n  Nothing was applied to the cluster."
            ),
            "{err}"
        );
        assert!(
            err.contains("Set `k8sVersion = \"1.31.4\";` in 'cluster-a's definition"),
            "{err}"
        );
    }

    /// A version that came from a platform's interface file is refused with
    /// both fixes: a new interface file, or an override in the definition.
    #[tokio::test]
    async fn an_inherited_mismatch_names_the_platform_and_both_fixes() {
        let api = FakeApi::new([]);
        api.serve_version("v1.31.4+k3s1", "1", "31");
        let connection = Connection::Context {
            name: Some("acme".to_string()),
            server: Some("https://acme.example:6443".to_string()),
        };
        let err = check(
            &api.client(),
            &connection,
            "acme-prod",
            Some("1.30"),
            Some("prod"),
        )
        .await
        .unwrap_err();
        assert!(
            matches!(err, VersionError::MismatchInherited { .. }),
            "{err}"
        );
        assert!(err.is_mismatch());
        let text = err.to_string();
        assert!(
            text.starts_with(
                "Kubernetes version mismatch for cluster 'acme-prod' on context acme (https://acme.example:6443)\n  Nothing was applied to the cluster."
            ),
            "{text}"
        );
        assert!(
            text.contains("`k8sVersion` from 'prod' interface:  1.30"),
            "{text}"
        );
        assert!(
            text.contains("- Export a new interface file from 'prod' for Kubernetes 1.31")
                && text.contains("- Or set `k8sVersion = \"1.31\";` in 'acme-prod's definition"),
            "{text}"
        );
        // The platform is not named when the version matches.
        check(
            &api.client(),
            &connection,
            "acme-prod",
            Some("1.31"),
            Some("prod"),
        )
        .await
        .unwrap();
    }

    /// A failed read of `/version` refuses with its cause.
    #[tokio::test]
    async fn a_failed_read_is_refused_with_its_cause() {
        let api = FakeApi::new([]);
        api.fail_next("/version", 1, 503);
        let err = check(
            &api.client(),
            &Connection::of_kubeconfig(None, Some("prod")),
            "cluster-a",
            Some("1.31"),
            None,
        )
        .await
        .unwrap_err();
        assert!(matches!(err, VersionError::Read { .. }), "{err}");
        assert!(!err.is_mismatch());
        let text = err.to_string();
        assert!(
            text.contains("Nothing was applied to the cluster."),
            "{text}"
        );
        assert!(
            text.starts_with("could not read the Kubernetes version from context prod"),
            "{text}"
        );
        assert!(text.contains("HTTP 503 "), "{text}");
    }

    /// A rollback gets one line on a mismatch and none otherwise, including
    /// when the version cannot be read.
    #[tokio::test]
    async fn a_rollback_gets_one_line_on_a_mismatch_only() {
        let api = FakeApi::new([]);
        api.serve_version("v1.31.4+k3s1", "1", "31");
        let prod = Connection::of_kubeconfig(None, Some("prod"));
        let line = note(&api.client(), &prod, "cluster-a", Some("1.30"))
            .await
            .unwrap();
        assert!(
            line.starts_with("Note: target build was made for Kubernetes 1.30, while context prod"),
            "{line}"
        );
        assert!(
            line.ends_with(
                "runs v1.31.4+k3s1; rolling back anyway so recovery is not blocked (after the incident, set `k8sVersion = \"1.31\";` in 'cluster-a', build, and deploy)."
            ),
            "{line}"
        );
        assert_eq!(
            note(
                &api.client(),
                &Connection::InCluster,
                "cluster-a",
                Some("1.31")
            )
            .await,
            None
        );

        let api = FakeApi::new([]);
        api.fail_next("/version", 1, 503);
        assert_eq!(
            note(
                &api.client(),
                &Connection::InCluster,
                "cluster-a",
                Some("1.30")
            )
            .await,
            None
        );
    }
}
