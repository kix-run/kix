+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload", "instances.<namespace>.<instance>.replicasPerDomain"]
id = "K9194"
permanent = true
+++
At availability `node` or `zone`, Kix refuses a `replicasPerDomain.count` at or above the workload's replica count, because every replica could then share one node or zone. Lower the count, or, if the replicas may share one node, set the instance's `availability` to `"pod"`.
