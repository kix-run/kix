+++
kind = "changed"
library = ["scope.mkResource", "scope.mkClusterResource", "scope.mkDeployment", "scope.mkStatefulSet", "scope.mkDaemonSet", "scope.mkJob", "scope.mkCronJob", "kix.service.fromWorkload"]
+++
`scope.mkResource`, `scope.mkClusterResource`, and the workload builders (`scope.mkDeployment`, `scope.mkStatefulSet`, `scope.mkDaemonSet`, `scope.mkJob`, and `scope.mkCronJob`) now reject unknown arguments with an error that names the builder, the resource, and the argument. For top-level manifest fields such as `rules` on a `Role`, the error shows how to set the field under `extra` (`extra.rules = ...;`). `kix.service.fromWorkload` also rejects arguments that neither it nor `scope.mkResource` accepts, such as `port` instead of `ports`, and lists its accepted arguments. Previously, these mistakes failed with `called with unexpected argument` and a stack trace. Clusters and packages that already build need no changes.
