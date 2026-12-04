+++
kind = "silent"
library = ["scope.helm.importChart", "kix.helmChart"]
+++
`scope.helm.importChart` and `kix.helmChart` now apply `strip.helmAnnotations` and `preserveAnnotationPrefixes` to the annotations on a workload's pod template, such as `checksum/config`, and `strip.defaultStrategy` no longer affects them. A chart import with `strip.defaultStrategy = false` used to keep every pod template annotation. It now loses the Helm ones, such as `checksum/*`, so its pods no longer restart when the chart's ConfigMap or Secret changes. To keep them, also set `strip.helmAnnotations = false`, or list their prefixes in `preserveAnnotationPrefixes`, such as `[ "checksum/" ]`.

A chart import with `strip.helmAnnotations = false` or `preserveAnnotationPrefixes` used to lose those pod template annotations. It now keeps them, so its workloads roll once on the first deploy after the upgrade. Nothing needs to change.
