//! How a CLI command that changes a cluster connects to it.

use kix::cluster::errors::FetchError;
use kix::cluster::session::{LazySession, Session};

/// Say which Kubernetes cluster the command's session connects to, then
/// return the session. Commands that change a cluster call this, so the
/// reader sees where the change goes before it starts.
pub async fn connect(session: &LazySession) -> Result<Session, FetchError> {
    session
        .get_announced(|connection| crate::say!("{}", connection.connecting()))
        .await
}
