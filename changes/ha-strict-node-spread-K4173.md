+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload", "kix.availability.spreadConstraints"]
id = "K4173"
permanent = true
+++
Kix refuses a `replicasPerDomain` without a `reason`, or with a `reason` that is not a string. Set `reason` to a sentence that says why several replicas may share a node or zone.
