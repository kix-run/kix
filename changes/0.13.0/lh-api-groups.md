+++
kind = "error"
id = "K2286"
library = ["scope.mkCRD", "scope.mkCRDRef", "kix.mkImport"]
remove-in = "0.14"
removed = true
+++
Set `holdsData` on any `scope.mkCRD` call, `scope.mkCRDRef` call, or `kix.mkImport` `crds` entry for a custom `*.k8s.io` API group, such as `objectstorage.k8s.io`, `groupsnapshot.storage.k8s.io`, or `policy.networking.k8s.io`. Set `holdsData = true` when deleting a resource of that kind loses data, `holdsData = false` when it does not, or a function `cr: bool` when the answer depends on the resource spec. Omitting `holdsData` on these declarations now fails the build with `[K2286]`. Previously, Kix treated every `*.k8s.io` group as built into Kubernetes, so it accepted custom `*.k8s.io` declarations without `holdsData` and assumed their resources held no data unless they set a storage field. Built-in Kubernetes API groups, Gateway API (`gateway.networking.k8s.io`), and volume snapshots (`snapshot.storage.k8s.io`) need no changes: Kix determines whether their resources hold data and still rejects `holdsData` on them.
