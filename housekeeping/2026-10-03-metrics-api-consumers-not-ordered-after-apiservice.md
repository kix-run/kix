# 2026-10-03 · `kix/lib/scope/validators.nix` · HPAs and the descheduler's KubernetesMetrics source are not ordered after the metrics.k8s.io APIService.

`scope.requireMetricsApi` and `checkHorizontalPodAutoscaler` check only that
the metricsApi role is served. They add no dependency on the metrics-server
instance, so on a fresh deploy an HPA or the descheduler can start before the
APIService is Available. HPAs report FailedGetResourceMetric until it is.
The descheduler retries: checked on kind on 2026-12-05 with `test-metrics-server` (descheduler v0.37.0). It started 31 seconds before the APIService became Available, logged `Error fetching metrics` every 5 seconds, did not restart, and stopped logging the error once the APIService was Available. So only the HPAs' startup errors remain.
