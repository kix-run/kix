+++
kind = "added"
library = ["kix.helmChart"]
+++
`kix.helmChart` now accepts `includeHooks`, `kubeVersion`, `extraFlags`, `extraEdges`, and `preserveAnnotationPrefixes` and forwards them to `scope.helm.importChart`, so inline Helm charts can configure hook rendering, `.Capabilities.KubeVersion`, extra `helm template` flags, intra-chart dependencies, and preserved annotations without wrapping the chart in a custom package.
