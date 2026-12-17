+++
kind = "error"
id = "K4238"
permanent = true
+++
When a cluster deploys a KEDA `ScaledObject` with a `cpu` or `memory` trigger, declare a `metrics-server` instance (`packages.experimental.metrics-server`), or set `cluster.roles.metricsApi.binding = "exclusive"` if the cluster already serves `metrics.k8s.io` outside Kix. KEDA turns `cpu` and `memory` triggers into a `HorizontalPodAutoscaler` that reads `metrics.k8s.io`. Kix now checks `ScaledObject` the same way it checks `HorizontalPodAutoscaler`, stopping the build when `cluster.roles.metricsApi.binding = "absent"` with no `metrics-server` instance and warning when `binding` is unset.
