+++
kind = "changed"
library = ["scope.mkCronJob"]
+++
You can now omit `spec.jobTemplate.spec.template.metadata.labels` in `scope.mkCronJob`: Kix defaults it to `scope.selectorLabels`. CronJobs that set their own pod template labels keep those labels unchanged.
