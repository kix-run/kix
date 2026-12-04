+++
kind = "added"
library = ["kix.helmChart"]
+++
`kix.helmChart` now accepts five options previously available only on `scope.helm.importChart`: `includeHooks` (to skip chart hooks), `kubeVersion` (to set `.Capabilities.KubeVersion`), `extraFlags` (to pass extra flags to `helm template`), `extraEdges` (to order resources within the chart), and `preserveAnnotationPrefixes` (to keep matching annotations when Kix strips Helm annotations). You no longer need to wrap an inline chart in a custom package to set them.
