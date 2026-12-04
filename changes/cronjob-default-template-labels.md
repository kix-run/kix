+++
kind = "changed"
library = ["scope.mkCronJob"]
+++
`scope.mkCronJob` no longer requires labels on the pod template. It puts `scope.selectorLabels` under the template's own labels, and labels the CronJob with `app.kubernetes.io/name` as the other workload builders do. A CronJob whose template sets its own labels without the selector labels now gets them too, so its pods carry the instance labels.
