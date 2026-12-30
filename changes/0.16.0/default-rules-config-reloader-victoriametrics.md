+++
kind = "fixed"
packages = ["experimental/prometheus-default-rules"]
+++

`ConfigReloaderSidecarErrors` in `prometheus-default-rules` could never fire with `victoria-metrics-operator`, whose config-reloader uses another name for the series. The alert now reads that name.
