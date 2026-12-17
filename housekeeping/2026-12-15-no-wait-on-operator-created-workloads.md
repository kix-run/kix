# 2026-12-15 · `kix/lib/core/` (readiness) · A deploy cannot wait on the DaemonSets and Deployments an operator creates, only on the custom resource's own status.

`experimental/datadog-agent` waits on its DatadogAgent's
`/status/agent/state` reaching `Running`. The operator reports `Running`
once every node agent pod runs the current template and at least one is
ready (`pkg/condition/condition.go` upstream, v1.32.0), so a deploy
finishes while most nodes may still be starting. The status also lags a
spec change: the operator reports which generation it acted on only when
it keeps ControllerRevisions, so the deploy can read the state from before
the change. The Cluster Agent Deployment is not part of the check at all.

Kix knows how to wait on a DaemonSet or Deployment it builds. It has no
way to wait on one an operator builds, though the package knows its name
(`<instance>-agent`, `<instance>-cluster-agent`) and its labels.

A readiness form that names operand workloads, such as
`readiness.operands = cr: [ { kind = "DaemonSet"; name = "${cr.metadata.name}-agent"; } ]`,
would let the deploy wait on each with the built-in rules (all pods
updated and ready, observed generation current), after the custom
resource's own condition.
