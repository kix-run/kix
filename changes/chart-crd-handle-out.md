+++
kind = "error"
id = "K5888"
library = ["scope.helm.importChart"]
+++
Replace `crds.<Kind>.mkCR` and `crds.<Kind>.cr` on a Helm chart CRD handle (`scope.helm.importChart`) with `crds.<Kind>.out.mkCR` and `crds.<Kind>.out.cr`, or pass `crds.<Kind>` directly to `scope.mkCR`. Chart CRD handles now match handles from `scope.mkCRD`, returning the CRD resource with `cr` and `mkCR` under `out`, so `scope.mkCR dep.out.crds.<Kind> args` also works when `dep` is a chart package.
