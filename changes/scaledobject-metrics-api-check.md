+++
kind = "error"
id = "K4238"
+++
Declare a `metrics-server` instance, or set `cluster.roles.metricsApi.binding = "exclusive"` if the cluster already runs one outside Kix, when deploying a KEDA `ScaledObject` with a `cpu` or `memory` trigger. KEDA translates those triggers into a `HorizontalPodAutoscaler` that reads `metrics.k8s.io`, so Kix now runs the same Metrics API check on `ScaledObject` as on `HorizontalPodAutoscaler`: stopping the build when `cluster.roles.metricsApi.binding = "absent"` with no `metrics-server` instance, and warning when `binding` is unset.
