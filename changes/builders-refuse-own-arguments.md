+++
kind = "error"
id = "K5421"
library = ["scope.mkResource", "scope.mkClusterResource", "scope.mkDeployment", "scope.mkStatefulSet", "scope.mkDaemonSet", "scope.mkJob", "scope.mkCronJob"]
+++
Remove `namespace` and `clusterDomain` from calls to `scope.mkResource` and `scope.mkClusterResource`, and remove `apiVersion` and `kind` from calls to `scope.mkDeployment`, `scope.mkStatefulSet`, `scope.mkDaemonSet`, `scope.mkJob`, and `scope.mkCronJob`. Previously, these builders overwrote those arguments with their own values instead of reporting an error; they now stop the build. Call the builder on `scope.forNamespace "<namespace>"` to place a resource in another namespace, set top-level `clusterDomain` in the cluster definition to change the cluster DNS suffix, and call the builder for the workload kind you want, such as `scope.mkStatefulSet`.
