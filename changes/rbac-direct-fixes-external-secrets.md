+++
kind = "changed"
packages = ["experimental/external-secrets"]
+++
The `external-secrets` controller's ClusterRole no longer grants `patch` on namespaces. The controller adds and removes the ClusterExternalSecret finalizer on a namespace with `update`, which it keeps. You do not need to change anything.
