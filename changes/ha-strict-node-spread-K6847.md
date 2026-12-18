+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload"]
id = "K6847"
permanent = true
+++
When a workload with more than one replica (or with `spec.replicas` unset) has a ceiling of `pod` or `node` below the level its instance asks for, write why its replicas cannot run on separate nodes or zones: `availability = { max = "pod"; reason = "..."; }` on its builder call, or `meta.availability.reason` beside the package's `meta.availability.max`. Kix now stops the build with `[K6847]` when an instance asks for `node` or `zone` and such a ceiling has no reason, or a reason of only blanks, because the ceiling lets the replicas share a node or zone with no record of why. A blank `meta.availability.reason` or builder `availability.reason` now fails the build wherever it is set.
