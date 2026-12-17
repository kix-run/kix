+++
kind = "added"
library = ["scope.createdPods"]
+++
No action is needed: existing clusters and packages build without changes. Package authors can now explain why pods use privileged or host-access settings such as `hostPath`, `hostNetwork`, `privileged`, Linux capabilities, or running as root. Pass `needs` on a workload builder (or `scope.mkResource` for `Pod`, `ReplicaSet`, and `ReplicationController`), such as `needs = { hostPath = "<reason>"; capabilities.NET_ADMIN = "<reason>"; };`, or pass `needs."<Kind>/<name>"` to `scope.helm.importChart` and `kix.helmChart`. When an operator or controller creates pods at runtime, declare their settings and reasons with `scope.createdPods { needs = { ... }; }` in `build`. Kix leaves `needs` out of rendered manifests and fails the build if an entry uses an unknown key, has an empty reason, or names a setting or value the pod spec does not use.
