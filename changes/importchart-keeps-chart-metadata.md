+++
kind = "fixed"
library = ["scope.helm.importChart", "kix.helmChart"]
+++
`scope.helm.importChart` and `kix.helmChart` now keep the metadata fields a chart renders besides the name, namespace, labels, and annotations, such as `finalizers` and `ownerReferences`. Kix dropped them before, so an object whose chart relies on a finalizer was deployed without it. Fields that only the API server sets, such as `uid` and `creationTimestamp`, are still left out. The first deploy after upgrading adds the kept fields to objects whose chart renders them.
