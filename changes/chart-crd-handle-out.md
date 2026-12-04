+++
kind = "error"
id = "K5888"
library = ["scope.helm.importChart"]
+++
A CRD handle from a Helm chart (`crds.<Kind>` from `scope.helm.importChart`) now has the same shape as one from `scope.mkCRD`: the CRD resource with `cr` and `mkCR` under `out`. `scope.mkCR dep.out.crds.<Kind> args` now works when the dependency is a chart. Replace `crds.<Kind>.mkCR` and `crds.<Kind>.cr` on a chart handle with `crds.<Kind>.out.mkCR` and `crds.<Kind>.out.cr`.
