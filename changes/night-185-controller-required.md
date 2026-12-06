+++
kind = "error"
id = "K2788"
library = ["scope.mkCRD", "scope.mkCRDRef"]
+++
Set `controller` on every `scope.mkCRD` and `scope.mkCRDRef` call in your packages and cluster definitions. Kix now stops the build with `[K2788]` when a CRD declaration omits it, and names the declaration and kind. Set it to the Deployment, StatefulSet, or DaemonSet that reconciles or reads resources of the kind (usually `controller = self.operator;`), an import marker for a workload outside Kix, or a list of them. Set `controller = null;` when nothing in the cluster acts on the kind, such as a package that installs CRDs only. Kix creates each custom resource after its controller and deletes it before, so a prune no longer removes an operator while its custom resources still wait on its finalizers. `kix.mkImport` `crds` entries are unchanged, and Kix's own packages already set `controller`.
