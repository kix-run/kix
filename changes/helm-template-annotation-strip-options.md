+++
kind = "fixed"
library = ["scope.helm.importChart"]
+++
`scope.helm.importChart` now applies `strip.helmAnnotations = false` and `preserveAnnotationPrefixes` to the pod template annotations of chart workloads, such as `checksum/config`. Before, Kix always removed them. `strip.defaultStrategy = false` now keeps only the default rollout strategy blocks and no longer also keeps the pod template annotations.
