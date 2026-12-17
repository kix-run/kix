+++
kind = "changed"
library = ["scope.helm.importChart", "kix.helmChart"]
+++
Kix now generates network policy rules for every `Service` referenced by a Helm chart workload (and suppresses `library.serviceReferenceWithoutAddress` on it), even when `deps` is unset on `scope.helm.importChart` or `kix.helmChart` and `patchResources` adds the reference. Previously, Kix treated non-address `Service` references such as `out.name` as network connections only when `deps` was non-empty.
