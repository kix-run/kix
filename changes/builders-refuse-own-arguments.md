+++
kind = "error"
id = "K5421"
library = ["scope.mkResource", "scope.mkClusterResource", "scope.mkDeployment", "scope.mkStatefulSet", "scope.mkDaemonSet", "scope.mkJob", "scope.mkCronJob"]
+++
A resource builder now refuses an argument it sets itself. Before, Kix dropped the value without a word. `scope.mkResource` and `scope.mkClusterResource` refuse `namespace` and `clusterDomain`; to build in another namespace, call the builder on `scope.forNamespace "<namespace>"`. The workload builders refuse `apiVersion` and `kind`; call the builder for the kind you want, such as `scope.mkStatefulSet`.
