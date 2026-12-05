+++
kind = "error"
id = "K5984"
library = ["scope.mkClusterResource"]
+++
If a build fails with `[K5984]`, rename the cluster-scoped object it names, such as an IngressClass, StorageClass, PriorityClass, or webhook configuration, to a valid Kubernetes name: lowercase letters, digits, `-`, and `.`, starting and ending with a letter or digit. Kix now checks these names during the build, as it already did for namespaced objects. Before, a name such as `Bad_Name` taken from an option passed `kix check` and `kix build` and failed only when `kix deploy` applied it. ClusterRole and ClusterRoleBinding are still exempt, because Kubernetes allows `:` in their names.
