+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload"]
id = "K6847"
permanent = true
+++
Add a non-empty `reason` string whenever `meta.availability.max` or a workload builder's `availability.max` caps a multi-replica or autoscaled workload at `"pod"` or `"node"` below the `"node"` or `"zone"` level requested for its instance (for example, `availability = { max = "pod"; reason = "..."; }` on the builder call, or `meta.availability.reason` on the package). Kix now fails the build with `[K6847]` when such a ceiling omits `reason`, because lowering the level allows replicas to share a node or zone without explanation. Setting `meta.availability.reason` or `availability.reason` to a whitespace-only string also now fails evaluation everywhere.
