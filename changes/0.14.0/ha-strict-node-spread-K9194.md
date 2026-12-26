+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload", "instances.<namespace>.<instance>.replicasPerDomain"]
id = "K9194"
permanent = true
+++
At availability `node` or `zone`, keep `replicasPerDomain.count` below the workload's replica count, or remove `replicasPerDomain` and lower the instance's `availability` (`"node"` if replicas can share a zone, or `"pod"` if they can share a node). Kix stops the build with `[K9194]` when `replicasPerDomain.count` is greater than or equal to `spec.replicas`, because all replicas could then land on a single node or zone.
