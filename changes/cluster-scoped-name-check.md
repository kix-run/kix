+++
kind = "fixed"
library = ["scope.mkClusterResource"]
+++
`kix check` and `kix build` now check the names of cluster-scoped objects, such as an IngressClass, StorageClass, PriorityClass, or webhook configuration, against the Kubernetes naming rules, as they already did for namespaced objects. A name such as `Bad_Name` taken from an option used to pass the build and fail only when `kix deploy` applied it. RBAC objects such as ClusterRole are still exempt, because Kubernetes allows `:` in their names.
