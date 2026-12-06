//! The one connection to a Kubernetes cluster that a command or the
//! operator uses.
//!
//! A [`Session`] holds the client and the [`Connection`] that names where it
//! connects, both made from one read of the kubeconfig. This module is the
//! only place that reads a kubeconfig or builds a client. The `clippy.toml`
//! of each crate that uses kube refuses the kube constructors everywhere else.
//!
//! The CLI opens its session through a [`LazySession`], which connects the
//! first time a command needs the cluster and hands every later caller the
//! same session. The session lasts as long as the command. The operator
//! opens one session with [`Session::for_operator`] and keeps it for the life
//! of the process.
//!
//! Opening a session reads `/version` once and refuses a server older than
//! [`kubernetes_version::MINIMUM`], for the CLI and the operator alike.

use std::sync::Arc;

use kube::{
    Client, Config,
    config::{KubeConfigOptions, Kubeconfig},
};

use super::binding::Connection;
use super::client::{PROBE_GRACE, ResiliencePolicy, build_client, probe_apiserver};
use super::errors::FetchError;
use super::kubernetes_version::{self, LiveVersion, VersionInfo};

/// A client and the cluster it connects to.
///
/// Cloning a session shares its client and the client's connections.
#[derive(Clone)]
pub struct Session {
    client: Client,
    connection: Connection,
}

impl Session {
    /// Read the kubeconfig once, describe the cluster that `context` (`None`
    /// for the current one) names, call `announce` with that description,
    /// then build the client, probe the API server, and refuse it when it is
    /// older than Kix supports.
    ///
    /// With no `context` and no kubeconfig that loads, connect with the
    /// in-cluster service account, as `kubectl` does in a Pod.
    async fn open(
        context: Option<&str>,
        policy: ResiliencePolicy,
        announce: impl FnOnce(&Connection),
    ) -> Result<Session, FetchError> {
        let (config, connection) = configure(context).await?;
        announce(&connection);
        let endpoint = config.cluster_url.to_string();
        let deadline = policy.connect_timeout + PROBE_GRACE;
        let preflight = policy.preflight;
        let client = build_client(config, policy, "kix")
            .await
            .map_err(|e| FetchError::ClientError(Box::new(e)))?;
        let info = if preflight {
            probe_apiserver(&client, &endpoint, deadline).await?
        } else {
            read_version(&client).await
        };
        require_supported(info)?;
        Ok(Session { client, connection })
    }

    /// Open the operator's session: the kubeconfig when one loads, which is
    /// how the operator runs outside a Pod, or else the in-cluster service
    /// account. The operator does not probe the API server, because its
    /// first request fails and is retried like any other. It refuses an API
    /// server older than Kix supports, as the CLI does.
    #[allow(clippy::disallowed_methods)]
    pub async fn for_operator(policy: ResiliencePolicy) -> Result<Session, FetchError> {
        let config = Config::infer().await.map_err(|e| FetchError::NoCluster {
            detail: e.to_string(),
        })?;
        let client = build_client(config, policy, "kix-operator")
            .await
            .map_err(|e| FetchError::ClientError(Box::new(e)))?;
        require_supported(read_version(&client).await)?;
        Ok(Session {
            client,
            connection: Connection::InCluster,
        })
    }

    /// Wrap a client built for a test, such as [`super::fake_api::FakeApi::client`].
    #[cfg(any(test, feature = "test-util"))]
    pub fn of_client(client: Client, connection: Connection) -> Session {
        Session { client, connection }
    }

    pub fn client(&self) -> &Client {
        &self.client
    }

    /// Return where the client connects, for messages and the binding check.
    pub fn connection(&self) -> &Connection {
        &self.connection
    }
}

/// Return what `/version` answers, or `None` when it cannot be read.
async fn read_version(client: &Client) -> Option<VersionInfo> {
    let request = http::Request::get("/version").body(Vec::new()).ok()?;
    match client.request::<VersionInfo>(request).await {
        Ok(info) => Some(info),
        Err(e) => {
            tracing::debug!(error = %e, "could not read /version");
            None
        }
    }
}

/// Refuse a server whose `/version` reports a version older than
/// [`kubernetes_version::MINIMUM`]. A server whose version Kix cannot read
/// goes on, and discovery still refuses one that does not serve the
/// aggregated discovery document.
fn require_supported(info: Option<VersionInfo>) -> Result<(), FetchError> {
    let Some(info) = info else {
        return Ok(());
    };
    match LiveVersion::of(info) {
        Ok(live) => Ok(kubernetes_version::require_supported(&live)?),
        Err(e) => {
            tracing::debug!(error = %e, "could not parse Kubernetes version from /version");
            Ok(())
        }
    }
}

/// Build the client config and the description of where it connects from
/// one read of the kubeconfig.
#[allow(clippy::disallowed_methods)]
async fn configure(context: Option<&str>) -> Result<(Config, Connection), FetchError> {
    let client_error = |e: kube::config::KubeconfigError| FetchError::ClientError(Box::new(e));
    if let Some(context) = context {
        let kubeconfig = Kubeconfig::read().map_err(client_error)?;
        let connection = Connection::of_kubeconfig(Some(&kubeconfig), Some(context));
        let options = KubeConfigOptions {
            context: Some(context.to_string()),
            ..Default::default()
        };
        let config = Config::from_custom_kubeconfig(kubeconfig, &options)
            .await
            .map_err(client_error)?;
        return Ok((config, connection));
    }
    // `Config::infer` falls back the same way, but it reads the kubeconfig
    // itself, so the description would come from a second read.
    let loaded = match Kubeconfig::read() {
        Ok(kubeconfig) => {
            let connection = Connection::of_kubeconfig(Some(&kubeconfig), None);
            Config::from_custom_kubeconfig(kubeconfig, &KubeConfigOptions::default())
                .await
                .map(|config| (config, connection))
        }
        Err(e) => Err(e),
    };
    let (mut config, connection) = match loaded {
        Ok(loaded) => loaded,
        // A CLI in a Pod has no context to name. `Connection::InCluster`
        // stands for the operator, whose messages say so.
        Err(kubeconfig) => match Config::incluster() {
            Ok(config) => (config, Connection::of_kubeconfig(None, None)),
            Err(in_cluster) => {
                return Err(FetchError::NoCluster {
                    detail: format!(
                        "failed to infer config: in-cluster: ({in_cluster}), kubeconfig: ({kubeconfig})"
                    ),
                });
            }
        },
    };
    config.apply_debug_overrides();
    Ok((config, connection))
}

/// The session of one CLI command, opened the first time it is needed.
///
/// Every clone shares one session, so the cluster name lookup, the plan, and
/// the deploy use one client. A failed open is not kept, and the next caller
/// tries again and reports its own error.
#[derive(Clone)]
pub struct LazySession {
    inner: Arc<LazyInner>,
}

struct LazyInner {
    context: Option<String>,
    policy: ResiliencePolicy,
    session: tokio::sync::OnceCell<Session>,
}

impl LazySession {
    /// Prepare to connect to the kube context `context` (`None` for the
    /// current one) with `policy`. Nothing is read until the first
    /// [`LazySession::get`].
    pub fn new(context: Option<String>, policy: ResiliencePolicy) -> LazySession {
        LazySession {
            inner: Arc::new(LazyInner {
                context,
                policy,
                session: tokio::sync::OnceCell::new(),
            }),
        }
    }

    /// Hold `session` as already open, for tests.
    #[cfg(any(test, feature = "test-util"))]
    pub fn of_session(session: Session) -> LazySession {
        let lazy = LazySession::new(None, ResiliencePolicy::default());
        let _ = lazy.inner.session.set(session);
        lazy
    }

    /// Return the session, opening it on first use.
    pub async fn get(&self) -> Result<Session, FetchError> {
        self.get_announced(|_| {}).await
    }

    /// Return the session as [`LazySession::get`] does, and call `announce`
    /// with where it connects. When the session is not open yet, `announce`
    /// runs after the kubeconfig is read and before Kix contacts the API
    /// server, so the reader learns the target even if the connection fails.
    pub async fn get_announced(
        &self,
        announce: impl FnOnce(&Connection),
    ) -> Result<Session, FetchError> {
        let inner = &self.inner;
        let mut announce = Some(announce);
        let session = inner
            .session
            .get_or_try_init(|| {
                let announce = announce.take().expect("the cell runs its initializer once");
                Session::open(inner.context.as_deref(), inner.policy.clone(), announce)
            })
            .await?
            .clone();
        // Another caller opened the session, or it was open already.
        if let Some(announce) = announce {
            announce(session.connection());
        }
        Ok(session)
    }
}

impl std::fmt::Debug for Session {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Session")
            .field("connection", &self.connection)
            .finish_non_exhaustive()
    }
}

impl std::fmt::Debug for LazySession {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("LazySession")
            .field("context", &self.inner.context)
            .field("open", &self.inner.session.initialized())
            .finish_non_exhaustive()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::cluster::fake_api::FakeApi;

    /// A server older than Kubernetes 1.30 is refused with the version it
    /// reports. 1.30 and newer pass, and so does a server whose version
    /// cannot be read.
    #[tokio::test]
    async fn a_server_older_than_the_minimum_is_refused() {
        let check = |git_version: Option<&str>| {
            let api = FakeApi::new([]);
            if let Some(v) = git_version {
                api.serve_version(v, "1", "");
            }
            async move { require_supported(read_version(&api.client()).await) }
        };
        let err = check(Some("v1.29.4+k3s1")).await.unwrap_err();
        let text = err.to_string();
        assert!(text.starts_with("[K7858]"), "{text}");
        assert!(text.contains("v1.29.4+k3s1"), "{text}");
        assert!(text.contains("1.30"), "{text}");
        for passes in [
            Some("v1.30.0"),
            Some("v1.37.1-gke.100"),
            Some("v2.0.0"),
            None,
        ] {
            assert!(check(passes).await.is_ok(), "{passes:?}");
        }
    }

    /// Write a kubeconfig with one cluster, context, and user named `name`
    /// whose server is `server`.
    fn write_kubeconfig(path: &std::path::Path, name: &str, server: &str, current: bool) {
        let current = if current {
            format!("current-context: {name}\n")
        } else {
            String::new()
        };
        std::fs::write(
            path,
            format!(
                "apiVersion: v1\nkind: Config\n{current}\
                 clusters:\n- name: {name}\n  cluster:\n    server: {server}\n\
                 contexts:\n- name: {name}\n  context:\n    cluster: {name}\n    user: {name}\n\
                 users:\n- name: {name}\n  user:\n    token: t\n"
            ),
        )
        .unwrap();
    }

    /// Answer one HTTP request on `listener` with an empty JSON object.
    async fn answer_once(listener: tokio::net::TcpListener) {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let (mut sock, _) = listener.accept().await.unwrap();
        let mut head = Vec::new();
        let mut buf = [0u8; 1024];
        while !head.windows(4).any(|w| w == b"\r\n\r\n") {
            let n = sock.read(&mut buf).await.unwrap();
            assert!(n > 0, "the client closed before sending a request");
            head.extend_from_slice(&buf[..n]);
        }
        sock.write_all(
            b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}",
        )
        .await
        .unwrap();
        sock.flush().await.unwrap();
    }

    /// Check every case that reads `KUBECONFIG` in one test, because tests
    /// run in parallel and share the process environment.
    ///
    /// - The client config and the description of where it connects come
    ///   from the same kubeconfig, for a named context and the current one.
    /// - Two files in `KUBECONFIG` merge.
    /// - With no kubeconfig and no in-cluster environment, the error says
    ///   Kix does not know which cluster to use.
    /// - A lazy session announces its target before the connection fails,
    ///   does not keep the failure, and connects on the next `get`.
    #[tokio::test]
    async fn the_kubeconfig_is_read_once_per_open() {
        let dir = tempfile::tempdir().unwrap();
        let a = dir.path().join("a");
        let b = dir.path().join("b");
        write_kubeconfig(&a, "a", "https://10.0.0.1:6443", true);
        write_kubeconfig(&b, "b", "https://10.0.0.2:6443", false);

        // SAFETY: no other test in this crate reads or writes `KUBECONFIG`
        // or the in-cluster variables.
        unsafe {
            std::env::remove_var("KUBERNETES_SERVICE_HOST");
            std::env::remove_var("KUBERNETES_SERVICE_PORT");
            std::env::set_var("KUBECONFIG", &a);
        }
        let current = configure(None).await;

        let merged = std::env::join_paths([&a, &b]).unwrap();
        unsafe { std::env::set_var("KUBECONFIG", &merged) };
        let merged_current = configure(None).await;
        let merged_named = configure(Some("b")).await;

        unsafe { std::env::set_var("KUBECONFIG", "/dev/null") };
        let nothing = configure(None).await;

        // A port that refuses connections, then answers on the second try.
        let closed = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = closed.local_addr().unwrap().port();
        drop(closed);
        let c = dir.path().join("c");
        write_kubeconfig(&c, "c", &format!("http://127.0.0.1:{port}"), true);
        unsafe { std::env::set_var("KUBECONFIG", &c) };
        let policy = ResiliencePolicy {
            connect_timeout: std::time::Duration::from_secs(1),
            ..ResiliencePolicy::default()
        };
        let lazy = LazySession::new(None, policy);
        let mut announced = Vec::new();
        let first = lazy.get_announced(|c| announced.push(c.describe())).await;
        let listener = tokio::net::TcpListener::bind(("127.0.0.1", port))
            .await
            .unwrap();
        let server = tokio::spawn(answer_once(listener));
        let second = lazy.get().await;
        unsafe { std::env::remove_var("KUBECONFIG") };

        let (config, connection) = current.unwrap();
        assert_eq!(config.cluster_url.to_string(), "https://10.0.0.1:6443/");
        assert_eq!(connection.describe(), "context a (https://10.0.0.1:6443)");

        let (config, connection) = merged_current.unwrap();
        assert_eq!(config.cluster_url.to_string(), "https://10.0.0.1:6443/");
        assert_eq!(connection.describe(), "context a (https://10.0.0.1:6443)");
        let (config, connection) = merged_named.unwrap();
        assert_eq!(config.cluster_url.to_string(), "https://10.0.0.2:6443/");
        assert_eq!(connection.describe(), "context b (https://10.0.0.2:6443)");

        let Err(err) = nothing else {
            panic!("an empty kubeconfig outside a Pod must not connect");
        };
        assert!(matches!(err, FetchError::NoCluster { .. }), "{err:?}");
        let text = err.to_string();
        assert!(
            text.contains("Kix does not know which Kubernetes cluster to use"),
            "{text}"
        );
        assert!(
            text.contains("in-cluster: (") && text.contains("kubeconfig: ("),
            "{text}"
        );

        let endpoint = format!("http://127.0.0.1:{port}");
        assert_eq!(announced, vec![format!("context c ({endpoint})")]);
        let Err(err) = first else {
            panic!("a refused port must not connect");
        };
        assert!(matches!(err, FetchError::ConnectFailed { .. }), "{err:?}");
        let session = second.expect("the next get must try again and connect");
        assert_eq!(
            session.connection().describe(),
            format!("context c ({endpoint})")
        );
        server.await.unwrap();
    }

    /// Every clone of a lazy session hands out the session it already holds.
    #[tokio::test]
    async fn clones_share_one_session() {
        let api = FakeApi::new([]);
        let lazy = LazySession::of_session(Session::of_client(
            api.client(),
            Connection::Context {
                name: Some("kind-a".into()),
                server: None,
            },
        ));
        let other = lazy.clone();
        let mut announced = None;
        let session = other
            .get_announced(|c| announced = Some(c.describe()))
            .await
            .unwrap();
        assert_eq!(announced.as_deref(), Some("context kind-a"));
        assert_eq!(session.connection().describe(), "context kind-a");
        assert!(lazy.get().await.is_ok());
    }
}
