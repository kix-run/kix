+++
kind = "changed"
library = ["scope.mkCronJob"]
+++
`scope.mkCronJob` now merges `scope.selectorLabels` into `spec.jobTemplate.spec.template.metadata.labels` by default (explicit pod template labels still take precedence), so you no longer have to set pod template labels manually. It also sets `app.kubernetes.io/name` and the pod template labels on the `CronJob` metadata, matching the other workload builders. Any existing `CronJob` whose pod template omitted `scope.selectorLabels` now receives them on the next deploy.
