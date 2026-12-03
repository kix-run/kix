# 2026-12-01 · `kix/lib/scope/builders.nix` · A resource builder accepts an argument it then overwrites, and says nothing.

`scope.mkResource { namespace = "other"; ... }` builds, and the resource lands in the instance's namespace, because `sealResource` sets `namespace` and `clusterDomain` after the package's arguments. `scope.mkDeployment { kind = "StatefulSet"; ... }` builds a Deployment for the same reason (`mkWorkload` sets `apiVersion` and `kind`). The author gets no warning that the value was dropped. `scope.forNamespace` is the supported way to build in another namespace.
