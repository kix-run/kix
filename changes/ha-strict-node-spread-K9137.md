+++
kind = "error"
library = ["scope.mkResource"]
id = "K9137"
permanent = true
+++
At availability `node` or `zone`, build a set of several pods as a Deployment (`scope.mkDeployment`) or a StatefulSet, not as a bare ReplicaSet or ReplicationController. Kix now stops the build with `[K9137]` when a ReplicaSet or ReplicationController may run more than one pod at those levels, because Kix gives it no spread, no `PodDisruptionBudget`, and no check, so its pods could share a node.
