+++
kind = "error"
id = "K0951"
library = ["scope.mkCRD", "scope.mkCRDRef", "kix.mkImport"]
+++
Add `holdsData = true` or `holdsData = false` (or a function from the custom resource to one of them, when the answer depends on the object) to every `scope.mkCRD` call, every `scope.mkCRDRef` call, and every `crds` entry of `kix.mkImport` in your own packages and cluster definitions. Kix now stops the build with `[K0951]` when one of them has no `holdsData`, and names the declaration and the kind. Use `true` when deleting a custom resource of the kind loses data that exists nowhere else, such as a database, a storage pool, a volume, or a message broker's queues. Use `false` when it does not, such as monitoring, certificates, policy, routing, or configuration. Kinds in a `*.k8s.io` group and in the other groups Kix treats as built-in take no `holdsData`, as before. The packages in this repository already declare it.
