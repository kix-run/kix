+++
kind = "added"
packages = ["kube-state-metrics"]
+++
`kube-state-metrics` reports whether each custom resource is ready, in the new series `kix_custom_resource_ready{group, kind, namespace, name, type}`. The value is 1 when the ready condition that the kind declares in `scope.mkCRD` or `scope.mkCRDRef` has the declared status, and 0 otherwise, so you can alert on a database or certificate that stops being ready after the deploy. Kix writes the configuration for every kind in the build whose readiness is a condition. No alert ships with it. To drop the series, add `--metric-denylist=kix_custom_resource_ready` to `extraArgs`.
