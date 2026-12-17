+++
kind = "changed"
packages = ["experimental/prometheus-operator"]
+++
`prometheus-operator` now runs v0.96.0 (was v0.95.2), with its CRDs and ClusterRole from that release. The first deploy restarts each Prometheus and Alertmanager pod once, because the operator gives them a new config-reloader image. The operator now writes a status on ServiceMonitors, PodMonitors, Probes, ScrapeConfigs, PrometheusRules, and AlertmanagerConfigs, because upstream turned on the `StatusForConfigurationResources` feature gate by default (add `--feature-gates=StatusForConfigurationResources=false` to `extraArgs` to turn it off). It now parses rules with the PromQL parser of Prometheus v3.16.0, so it accepts duration expressions and the smoothed and anchored range selector modifiers, which older Prometheus versions refuse. The CRDs add fields such as `autoGomemlimit` and `corsOrigin` on Alertmanager and `mode` on remote write. To go back, run `kix rollback` or deploy the previous Kix version.
