+++
kind = "fixed"
packages = ["kube-state-metrics", "experimental/alertmanager", "experimental/prometheus"]
+++

Prometheus now also scrapes the config-reloader of `prometheus` and `alertmanager`, and the metrics of `kube-state-metrics` about itself. The alerts of `prometheus-default-rules` that read them, such as `ConfigReloaderSidecarErrors` and `KubeStateMetricsListErrors`, could never fire before.
