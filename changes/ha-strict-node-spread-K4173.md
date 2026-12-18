+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload", "kix.availability.spreadConstraints"]
id = "K4173"
permanent = true
+++
Set `reason` on every `replicasPerDomain` entry to a string explaining why multiple replicas can share a node or zone. Kix stops the build with `[K4173]` when `replicasPerDomain.reason` is missing, is not a string, or holds only blanks.
