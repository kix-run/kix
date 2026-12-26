+++
kind = "fixed"
library = ["scope.helm.importChart", "kix.helmChart"]
+++
`scope.helm.importChart` and `kix.helmChart` now build Helm charts that render `CronJob` resources. Previously, a chart `CronJob` failed the build because both functions passed it to `scope.mkResource`, which rejects workload kinds. Kix now validates chart `CronJob` pod templates and generates network policies for their pods, as it does for other chart workloads. When `networkPolicy.enable = true`, a chart `CronJob` must set `spec.jobTemplate.spec.template.metadata.labels`. Because a `CronJob` has no `spec.selector`, generated network policies use those labels to select its pods.
