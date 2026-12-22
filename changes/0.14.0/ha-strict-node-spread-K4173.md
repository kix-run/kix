+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload", "kix.availability.spreadConstraints"]
id = "K4173"
permanent = true
+++
Set `reason` on every `replicasPerDomain` entry to a non-empty string explaining why multiple replicas can share a node or zone. Kix fails the build with `[K4173]` when `replicasPerDomain.reason` is missing, is not a string, or contains only whitespace.
