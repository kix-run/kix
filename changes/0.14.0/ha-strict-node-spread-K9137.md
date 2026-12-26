+++
kind = "error"
library = ["scope.mkResource"]
id = "K9137"
permanent = true
+++
At availability `node` or `zone`, replace any standalone `ReplicaSet` or `ReplicationController` that runs (or omits `spec.replicas` so it could run) multiple pods with a `Deployment` (`scope.mkDeployment`) or `StatefulSet` (`scope.mkStatefulSet`), or set `spec.replicas = 1`. Kix now fails the build with `[K9137]` when a `ReplicaSet` or `ReplicationController` can run more than one pod at `node` or `zone`, because Kix does not derive spread constraints or a `PodDisruptionBudget` for those controller kinds.
