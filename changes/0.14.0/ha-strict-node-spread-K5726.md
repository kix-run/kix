+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload", "kix.availability.spreadConstraints"]
id = "K5726"
permanent = true
+++
Write every `replicasPerDomain` setting as `{ count; reason; }` with `count` set to an integer of `2` or more, or remove `replicasPerDomain` to keep the default limit of one replica per node or zone. Kix stops the build with `[K5726]` when `replicasPerDomain` has any other shape or sets `count` below `2`.
