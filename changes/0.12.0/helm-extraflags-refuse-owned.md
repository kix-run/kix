+++
kind = "error"
id = "K5336"
library = ["scope.helm.importChart", "kix.helmChart"]
permanent = true
+++
Remove `--values` (`-f`), `--namespace` (`-n`), `--include-crds`, `--no-hooks`, and `--kube-version` from `extraFlags` on `scope.helm.importChart` and `kix.helmChart`. Configure them through `includeCrds`, `includeHooks`, `kubeVersion`, `values` (or `config.values` on a `kix.helmChart` instance), and `namespace` on `scope.helm.importChart` (or the instance's namespace for `kix.helmChart`). Kix already passes those flags to `helm template`, and repeating them in `extraFlags` previously altered the rendered manifests. Kix now stops the build instead.
