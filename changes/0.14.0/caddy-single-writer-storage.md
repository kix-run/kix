+++
kind = "changed"
packages = ["experimental/caddy"]
+++
No configuration changes are needed unless you set `replicas` above `1` on a `caddy` instance whose `storage` claim is not `ReadWriteMany` (see `[K3658]`). When `storage` does not support `ReadWriteMany`, `caddy` now defaults to 1 replica, caps the Deployment at `availability.max = "none"`, uses the `Recreate` rollout strategy, and omits the `HorizontalPodAutoscaler`, because pods on different nodes cannot mount the volume at the same time. The `replicas` option now defaults to `null`, choosing 1 replica for single-node storage and scaling with the availability level otherwise. Previously, `caddy` ran two replicas at `node` and `zone` availability even with single-node storage, leaving the second pod permanently `Pending`.
