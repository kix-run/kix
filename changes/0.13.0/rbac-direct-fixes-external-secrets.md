+++
kind = "changed"
packages = ["experimental/external-secrets"]
+++
No action is needed. The `external-secrets` controller's `ClusterRole` no longer grants `patch` on `namespaces`. It keeps `get`, `list`, `watch`, and `update` on `namespaces`, and the controller uses `update` to add and remove `ClusterExternalSecret` finalizers.
