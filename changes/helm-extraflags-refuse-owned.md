+++
kind = "error"
id = "K5336"
library = ["scope.helm.importChart", "kix.helmChart"]
+++
A chart's `extraFlags` can no longer hold `--values`, `--namespace`, `--include-crds`, `--no-hooks`, or `--kube-version` (or `-f` or `-n`). Kix passes these flags itself, and a second copy changed what `helm template` rendered. Remove the flag and set the matching argument instead: `values`, `namespace`, `includeCrds`, `includeHooks`, or `kubeVersion`.
