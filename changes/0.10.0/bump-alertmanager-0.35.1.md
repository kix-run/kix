+++
kind = "fixed"
packages = ["experimental/alertmanager"]
+++
`alertmanager` runs Alertmanager v0.35.1, a bug fix release over v0.35.0. Alertmanager used to close an idle HTTP connection after 90 seconds, but Prometheus keeps its connections open for up to five minutes. An alert that Prometheus sent on a connection Alertmanager had already closed failed. Alertmanager now keeps idle connections for six minutes, so those sends no longer fail. Nothing in your configuration changes, and the first deploy restarts each Alertmanager pod once. To go back to v0.35.0, set `image.tag` to `v0.35.0` and `image.digest` to `sha256:5f6e66c01bd610aef6dd671642a52eee775fd3a89bd8788ebada33efaf373d10`. Alertmanager v0.35.0 reads the files v0.35.1 writes.
