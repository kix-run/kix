+++
kind = "error"
id = "K0951"
library = ["scope.mkCRD", "scope.mkCRDRef", "kix.mkImport"]
permanent = true
+++
Set `holdsData` on every `scope.mkCRD` call, `scope.mkCRDRef` call, and `kix.mkImport` `crds` entry in your packages and cluster definitions. Kix now stops the build with `[K0951]` when a CRD declaration omits `holdsData`, and names the declaration and kind. Set `holdsData = true` when deleting a resource of that kind loses data stored nowhere else (such as a database, volume, storage pool, or message queue), `holdsData = false` when it does not (such as monitoring rules, certificates, policies, routes, or configuration), or a function `cr: bool` when the answer depends on the resource spec. Built-in API groups (including all `*.k8s.io` groups) still omit `holdsData`, and Kix's own packages already set it.
