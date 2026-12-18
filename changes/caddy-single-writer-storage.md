+++
kind = "changed"
packages = ["experimental/caddy"]
+++
The `caddy` package now runs one replica when its `storage` claim is not `ReadWriteMany`, because pods on several nodes cannot mount it. That Deployment declares `availability.max = "none"` with its reason, rolls out with `Recreate`, and has no HorizontalPodAutoscaler. `replicas` now defaults to null, which takes the count from the availability level as before, or 1 in that case. Previously the package ran two replicas at `node` and `zone`, and the second waited `Pending` for good.
