+++
kind = "added"
library = ["kix.checksums", "kix.storage.classNameFor", "scope.rbac.mkRoleSet", "scope.rbac.mkClusterRoleSet"]
+++
Three helpers shorten a package. `kix.checksums` writes the `checksum/` annotations that restart pods, and skips a dependency that is not set or has no content hash. `kix.storage.classNameFor` returns the StorageClass for a claim: the one the instance sets, or else the cluster's. `scope.rbac.mkRoleSet` and `scope.rbac.mkClusterRoleSet` accept a ServiceAccount resource in `subjects`, such as `subjects = [ self.serviceAccount ]`.
