+++
kind = "silent"
library = ["scope.helm.importChart", "scope.helm.importChartCrds", "kix.helmChart"]
+++
If a Helm chart sets `metadata.finalizers`, remove its resources while the controller that clears those finalizers is still running, then remove the controller in a later deploy once they are gone. Do not remove both in the same deploy, because Kubernetes keeps a deleted resource on the cluster until its finalizers are removed. `kix.helmChart`, `scope.helm.importChart`, and `scope.helm.importChartCrds` now keep `finalizers` and any other non-null `metadata` fields a chart renders, except `ownerReferences` and fields set by the Kubernetes API server (such as `uid` and `creationTimestamp`). Previously, they kept only `name`, `namespace`, `labels`, and `annotations`. On the first deploy after upgrading, Kix adds any newly kept `metadata` fields to existing chart resources.
