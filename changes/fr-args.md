+++
kind = "changed"
library = ["scope.mkResource", "scope.mkClusterResource", "scope.mkDeployment", "scope.mkStatefulSet", "scope.mkDaemonSet", "scope.mkJob", "scope.mkCronJob", "kix.service.fromWorkload"]
+++
A resource builder that receives an argument it does not take now stops with an error that names the builder, the object, and the argument, and says to set a top-level manifest field under `extra` (for example `extra.rules` on a Role). `kix.service.fromWorkload` refuses a name that neither it nor `scope.mkResource` takes, such as `port` for `ports`, and lists its own arguments. Before, the build stopped with `called with unexpected argument` and a stack trace. Definitions that built before build the same.
