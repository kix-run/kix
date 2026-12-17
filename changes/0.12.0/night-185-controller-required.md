+++
kind = "error"
id = "K2788"
library = ["scope.mkCRD", "scope.mkCRDRef"]
permanent = true
+++
If you call `scope.mkCRD` or `scope.mkCRDRef` in your own packages or cluster definitions, add `controller` to each declaration. Built-in packages and `kix.mkImport` `crds` entries need no changes. Kix now stops the build with `[K2788]` when `scope.mkCRD` or `scope.mkCRDRef` omits `controller`. Set `controller` to the `Deployment`, `StatefulSet`, or `DaemonSet` that reconciles or reads custom resources of that kind (usually `controller = self.operator;`), a workload imported with `kix.mkImport`, or a list of them. Set `controller = null;` when no workload in the cluster handles the kind, or when another package runs the controller and cannot be referenced there (such as a package that only installs CRDs). Kix waits for the controller to be ready before creating custom resources and deletes custom resources before their controller, so pruning does not remove an operator before it can clear its finalizers.
