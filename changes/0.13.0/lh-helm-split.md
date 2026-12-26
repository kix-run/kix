+++
kind = "error"
library = ["kix.wrapHelmResource", "scope.helm.wrapHelmResource"]
id = "K5369"
remove-in = "0.14"
removed = true
+++
Replace `kix.wrapHelmResource` and `scope.helm.wrapHelmResource` in packages and cluster definitions with `scope.helm.importChart` (or `scope.helm.importChartCrds` when you need only the chart's `CustomResourceDefinition` resources) and select the resources you need from the returned collection. Reading `wrapHelmResource` now fails evaluation with `[K5369]`, because wrapping a single chart object bypassed the chart-wide settings and resource wiring that `importChart` applies.
