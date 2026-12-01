+++
kind = "changed"
library = ["scope.mkResource", "scope.mkClusterResource", "scope.mkDeployment", "scope.mkStatefulSet", "scope.mkDaemonSet", "scope.mkJob", "scope.mkCronJob"]
+++
Existing clusters and packages need no changes. When you pass an unknown argument to `scope.mkResource`, `scope.mkClusterResource`, or a workload builder (`scope.mkDeployment`, `scope.mkStatefulSet`, `scope.mkDaemonSet`, `scope.mkJob`, or `scope.mkCronJob`), the error now names the instance, the builder, the resource, and the argument. It also shows how to put `spec` fields under `spec` and top-level manifest fields under `extra` (such as `extra.rules = ...;` on a `Role`). Previously, the build stopped with `called with unexpected argument` and a stack trace.
