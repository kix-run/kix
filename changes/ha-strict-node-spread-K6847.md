+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload"]
id = "K6847"
permanent = true
+++
When a workload with more than one replica (or with `spec.replicas` unset) has a ceiling of `pod`, write why its replicas cannot run on separate nodes: `availability = { max = "pod"; reason = "..."; }` on its builder call, or `meta.availability.reason` beside the package's `meta.availability.max`. Kix now stops the build with `[K6847]` when an instance asks for `node` or `zone` and such a ceiling has no reason, because the ceiling lets the replicas share a node with no record of why.
