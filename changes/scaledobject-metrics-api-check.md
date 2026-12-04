+++
kind = "error"
id = "K4238"
+++
A KEDA ScaledObject with a `cpu` or `memory` trigger now gets the same Kubernetes Metrics API (`metrics.k8s.io`) check as a HorizontalPodAutoscaler. KEDA turns those triggers into an HPA that reads resource metrics, and without metrics-server it never scales. The build fails when `cluster.roles.metricsApi.binding = "absent"` and no metrics-server instance is declared, and warns when the binding is unset. Add a `metrics-server` instance, or set `cluster.roles.metricsApi.binding = "exclusive"` when the cluster already runs one.
