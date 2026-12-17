+++
kind = "error"
id = "K5888"
library = ["scope.helm.importChart"]
remove-in = "0.13"
removed = true
+++
On CRDs rendered by `scope.helm.importChart` (including `dep.out.crds.<Kind>` on a chart package), replace `crds.<Kind>.mkCR` and `crds.<Kind>.cr` with `crds.<Kind>.out.mkCR` and `crds.<Kind>.out.cr`, or pass `crds.<Kind>` directly to `scope.mkCR`. `scope.helm.importChart` now returns each CRD resource in the same shape as `scope.mkCRD`, with `cr` and `mkCR` under `out`, so `scope.mkCR dep.out.crds.<Kind> args` works for chart packages too.
