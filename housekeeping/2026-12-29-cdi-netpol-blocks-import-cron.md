# 2026-12-29 · `kix/packages/experimental/cdi` · A DataImportCron finds no new image under network policy.

cdi-deployment creates a CronJob and a first Job in CDI's own namespace, whose
pods (`cdi.kubevirt.io/dataImportCronPoller`) ask the registry for the newest
digest and write it to the DataImportCron through the API server
(`pkg/controller/dataimportcron-controller.go`, CDI v1.67.0). No policy in
`kix/packages/experimental/cdi/default.nix` selects them, so under default
deny they reach neither. Imports with `pullMethod = "node"` do not use them.

Repair: an entry in `operandPolicies` for that label with egress to DNS, the
API server, and the registries, as in CDI's own `newEgressFromPollerNP`. Read
in the code; to prove it, deploy a DataImportCron with a schedule on a cluster
with Cilium.
