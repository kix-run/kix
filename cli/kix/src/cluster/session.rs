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

use std::sync::Arc;

use kube::{
    Client, Config,
    config::{KubeConfigOptions, Kubeconfig},
};

use super::binding::Connection;
use super::client::{PROBE_GRACE, ResiliencePolicy, build_client, probe_apiserver};
use super::errors::FetchError;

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
    /// then build the client and probe the API server.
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
        if preflight {
            probe_apiserver(&client, &endpoint, deadline).await?;
        }
        Ok(Session { client, connection })
    }

    /// Open the operator's session: the kubeconfig when one loads, which is
    /// how the operator runs outside a Pod, or else the in-cluster service
    /// account. The operator does not probe the API server, because its
    /// first request fails and is retried like any other.
    #[allow(clippy::disallowed_methods)]
    pub async fn for_operator(policy: ResiliencePolicy) -> Result<Session, FetchError> {
        let config = Config::infer().await.map_err(|e| FetchError::NoCluster {
            detail: e.to_string(),
        })?;
        let client = build_client(config, policy, "kix-operator")
            .await
            .map_err(|e| FetchError::ClientError(Box::new(e)))?;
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

    /// The client config and the description of where it connects come from
    /// the same kubeconfig, for a named context and for the current one.
    /// One test sets `KUBECONFIG`, so no other test races it.
    #[tokio::test]
    async fn the_config_and_its_description_come_from_one_kubeconfig() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("config");
        std::fs::write(
            &path,
            "apiVersion: v1\nkind: Config\ncurrent-context: a\n\
             clusters:\n\
             - name: a\n  cluster:\n    server: https://10.0.0.1:6443\n\
             - name: b\n  cluster:\n    server: https://10.0.0.2:6443\n\
             contexts:\n\
             - name: a\n  context:\n    cluster: a\n    user: u\n\
             - name: b\n  context:\n    cluster: b\n    user: u\n\
             users:\n- name: u\n  user:\n    token: t\n",
        )
        .unwrap();
        // SAFETY: no other test in this crate reads or writes `KUBECONFIG`.
        unsafe { std::env::set_var("KUBECONFIG", &path) };
        let current = configure(None).await;
        let named = configure(Some("b")).await;
        unsafe { std::env::remove_var("KUBECONFIG") };

        let (config, connection) = current.unwrap();
        assert_eq!(config.cluster_url.to_string(), "https://10.0.0.1:6443/");
        assert_eq!(connection.describe(), "context a (https://10.0.0.1:6443)");
        let (config, connection) = named.unwrap();
        assert_eq!(config.cluster_url.to_string(), "https://10.0.0.2:6443/");
        assert_eq!(connection.describe(), "context b (https://10.0.0.2:6443)");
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
