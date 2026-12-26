+++
kind = "fixed"
library = ["scope.mkCRD", "scope.mkCRDRef", "kix.mkImport", "scope.helm.importChart"]
+++
Passing an unknown argument to `scope.mkCRD` or `scope.mkCRDRef` (`[K9267]`) now reports the calling instance (and its package, for built-in packages). Invalid `readiness` or `factBehavior` values on `scope.mkCRD` now identify the declaration as `scope.mkCRD <plural>.<group> in <namespace>/<instance>` instead of `mkCRD <instance>`. When a `kinds` entry on `scope.helm.importChart` or `kix.helmChart` sets `holdsData` to a function that returns a value other than `true` or `false`, errors for custom resources built from the chart's `crds` (or `out.crds`) now name that `kinds` entry instead of the chart's `CustomResourceDefinition`.
