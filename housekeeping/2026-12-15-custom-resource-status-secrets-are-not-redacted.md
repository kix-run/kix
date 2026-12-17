# 2026-12-15 · `cli/kix/src/cluster/owned_view.rs` · Kix redacts the values of Secrets only, so a credential an operator writes into a custom resource's status reaches snapshots and plans in clear text.

`Observed::redacted` hides `data` and `stringData` and drops the
`last-applied-configuration` annotation when the object is a Secret
(`owned_view.rs`, `redacted`). Every other kind is shown as read. Some
operators copy a credential into the status of the custom resource they
reconcile: the Datadog Operator keeps the Cluster Agent token it generates
in a DatadogAgent's `status.clusterAgent.generatedToken`
(`internal/controller/datadogagent/dependencies.go` upstream, v1.32.0).
`kix snapshot` and the live side of a plan then write that token into
files and plan documents.

`experimental/datadog-agent` avoids it by naming a Secret in
`global.clusterAgentTokenSecret`. A package author has to know to do that,
and nothing checks.

Options:

- A per-kind list of status paths that hold credentials, declared on the
  CRD (`scope.mkCRD { redact = [ "/status/clusterAgent/generatedToken" ]; }`)
  and applied wherever Kix shows a live object.
- Drop `status` from every live custom resource in snapshots and plans.
  A reader then loses the status for every kind, not only the ones that
  hold credentials.
- A scorecard or vendoring check that flags CRD status fields whose names
  look like credentials (`token`, `password`, `key`), so the author decides
  per field.
