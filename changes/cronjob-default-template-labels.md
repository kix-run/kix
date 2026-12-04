+++
kind = "changed"
library = ["scope.mkCronJob"]
+++
`scope.mkCronJob` no longer requires labels on the pod template. When `spec.jobTemplate.spec.template.metadata.labels` is not set, it now uses `scope.selectorLabels`. A CronJob that sets its own pod template labels builds exactly as before.
