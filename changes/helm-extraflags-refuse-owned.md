+++
kind = "error"
id = "K5336"
library = ["scope.helm.importChart", "kix.helmChart"]
+++
Remove `--values` (`-f`), `--namespace` (`-n`), `--include-crds`, `--no-hooks`, and `--kube-version` from `extraFlags` on `scope.helm.importChart` and `kix.helmChart`, and use `values`, `namespace`, `includeCrds`, `includeHooks`, or `kubeVersion` instead. Kix already passes those flags to `helm template` itself, and a duplicate in `extraFlags` previously altered the rendered manifests; Kix now stops the build when `extraFlags` includes any of them.
