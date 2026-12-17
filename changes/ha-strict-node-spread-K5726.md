+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload", "kix.availability.spreadConstraints"]
id = "K5726"
permanent = true
+++
Kix refuses a `replicasPerDomain` whose `count` is not a whole number of 2 or more, or that is not `{ count; reason; }`. To keep one replica per node or zone, the default, remove `replicasPerDomain`.
