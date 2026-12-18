+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload"]
packages = ["experimental/caddy"]
id = "K3658"
permanent = true
+++
At availability `node` or `zone`, a Deployment or StatefulSet with more than one replica (or with `spec.replicas` unset) that mounts a PersistentVolumeClaim needs the claim to have the `ReadWriteMany` or `ReadOnlyMany` access mode. Otherwise run one replica with a ceiling and its reason, or, for a StatefulSet, give each replica its own claim with `volumeClaimTemplates`. Kix now stops the build with `[K3658]` in that case, because Kix keeps the replicas on separate nodes and a `ReadWriteOnce` or `ReadWriteOncePod` claim mounts on one node, so every replica but one waited `Pending` and its `PodDisruptionBudget` blocked every drain. For the `caddy` package, set `replicas` to 1 or leave it unset when its `storage` claim is not `ReadWriteMany`.
