+++
kind = "error"
id = "K5984"
library = ["scope.mkClusterResource"]
permanent = true
+++
If a build fails with `[K5984]`, rename the reported cluster-scoped resource, such as an `IngressClass`, `StorageClass`, `PriorityClass`, or webhook configuration. Names must use only lowercase letters, digits, `-`, and `.`, start and end with a letter or digit, and be at most 253 characters (for a `Namespace`, at most 63 characters and no `.`). `ClusterRole` and `ClusterRoleBinding` remain exempt because Kubernetes allows `:` in their names. Kix now checks cluster-scoped resource names during the build, as it already did for namespaced resources. Previously, an invalid name such as `Bad_Name` passed `kix check` and `kix build` and failed only when `kix deploy` applied it.
