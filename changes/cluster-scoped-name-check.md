+++
kind = "fixed"
library = ["scope.mkClusterResource"]
+++
If a build now rejects a cluster-scoped resource's name, update the package, option, or instance definition to use a valid Kubernetes name. Kix now checks the names of cluster-scoped resources from packages during the build, as it already does for namespaced resources. Previously, an invalid name such as `Bad_Name` on an `IngressClass`, `StorageClass`, `PriorityClass`, or webhook configuration passed `kix check` and `kix build` and failed only when `kix deploy` applied it. `ClusterRole` and `ClusterRoleBinding` are exempt, because Kubernetes allows characters such as `:` in their names.
