+++
kind = "fixed"
library = ["scope.helm.importChart", "importChartCrds", "kix.helmChart"]
+++
`scope.helm.importChart`, `importChartCrds`, and `kix.helmChart` now keep additional `metadata` fields rendered by a chart, such as `finalizers` and `ownerReferences`. Previously, Kix dropped all `metadata` fields except `name`, `namespace`, `labels`, and `annotations`, so chart resources were deployed without them. On the first deploy after upgrading, Kix adds those fields to existing chart resources when the chart renders them. Kix still omits fields set by the Kubernetes API server, such as `uid` and `creationTimestamp`.
