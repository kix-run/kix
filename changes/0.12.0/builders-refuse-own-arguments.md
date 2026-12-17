+++
kind = "error"
id = "K5421"
library = ["scope.mkResource", "scope.mkClusterResource", "scope.mkDeployment", "scope.mkStatefulSet", "scope.mkDaemonSet", "scope.mkJob", "scope.mkCronJob"]
permanent = true
+++
Remove `namespace` and `clusterDomain` from calls to `scope.mkResource`, `scope.mkClusterResource`, and the five workload builders (`scope.mkDeployment`, `scope.mkStatefulSet`, `scope.mkDaemonSet`, `scope.mkJob`, and `scope.mkCronJob`), and remove `apiVersion` and `kind` from calls to those workload builders. Previously, these builders overwrote those arguments with their own values. Kix now stops the build instead. To put a namespaced resource in another namespace, call the builder on `scope.forNamespace "<namespace>"` (cluster-scoped resources have no namespace). To change the cluster DNS suffix, set top-level `clusterDomain` in the cluster definition. To build a different workload kind, call its builder, such as `scope.mkStatefulSet`.
