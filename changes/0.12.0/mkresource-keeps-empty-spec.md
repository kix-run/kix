+++
kind = "fixed"
library = ["scope.mkResource", "scope.mkCR"]
+++
`scope.mkResource`, `scope.mkClusterResource`, and `scope.mkCR` now include `spec: {}` in the manifest when a package passes `spec = { }`. Previously, Kix omitted an empty `spec`, so custom resources whose CRD requires `spec` (such as StackGres `SGPoolingConfig` and `SGScript`) failed when `kix deploy` applied them. Leaving `spec` unset still omits it from the manifest. Built-in packages do not pass `spec = { }`, so their manifests do not change.
