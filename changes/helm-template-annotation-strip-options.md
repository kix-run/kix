+++
kind = "fixed"
library = ["scope.helm.importChart"]
+++
`scope.helm.importChart` (and `kix.helmChart`) now honors `strip.helmAnnotations = false` and `preserveAnnotationPrefixes` on workload pod template annotations (such as `checksum/config`), instead of stripping them whenever `strip.defaultStrategy` was enabled. Setting `strip.defaultStrategy = false` now preserves only default rollout strategy blocks and no longer keeps Helm pod template annotations as a side effect; set `strip.helmAnnotations = false` or `preserveAnnotationPrefixes` if you want to keep those annotations too.
