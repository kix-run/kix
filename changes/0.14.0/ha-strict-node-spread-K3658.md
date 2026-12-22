+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload"]
packages = ["experimental/caddy"]
id = "K3658"
permanent = true
+++
At availability `node` or `zone`, if a multi-replica Deployment or StatefulSet (or one with `spec.replicas` unset) mounts a shared PersistentVolumeClaim, give that claim `ReadWriteMany` or `ReadOnlyMany` access, switch a StatefulSet to per-pod `volumeClaimTemplates`, or run 1 replica (`spec.replicas = 1`, with `availability = { max = "none"; reason = "..."; }` on the workload builder). For the `caddy` package, set `replicas = 1` or leave `replicas` unset when `storage` is not `ReadWriteMany`. Kix now fails the build with `[K3658]` when a workload spread across nodes mounts a single-node claim (`ReadWriteOnce` or `ReadWriteOncePod`). Previously, only one pod could mount the volume, leaving the remaining replicas permanently `Pending` while the `PodDisruptionBudget` blocked node drains.
