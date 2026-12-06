+++
kind = "silent"
library = ["scope.helm.importChart", "kix.helmChart"]
+++
If you set `strip.defaultStrategy = false` on `scope.helm.importChart` or `kix.helmChart` and rely on Helm annotations on pod templates (such as `checksum/*` to restart pods when a `ConfigMap` or `Secret` changes), also set `strip.helmAnnotations = false` or list those prefixes in `preserveAnnotationPrefixes` (for example, `[ "checksum/" ]`). Previously, `strip.defaultStrategy = false` kept all pod template annotations as a side effect. `strip.helmAnnotations` and `preserveAnnotationPrefixes` now control pod template annotations directly, independent of `strip.defaultStrategy`.

If you already set `strip.helmAnnotations = false` or `preserveAnnotationPrefixes`, Kix now keeps those annotations on pod templates too instead of stripping them. Affected workloads roll once on the first deploy after upgrading, and no configuration change is needed.
