# 2026-12-29 · `kix/packages/experimental/prometheus-default-rules/default.nix` · A cluster with the VictoriaMetrics operator and without `victoria-metrics-alert` has no `Watchdog` alert.

`prometheus-default-rules` leaves out its `Watchdog` when the operator is VictoriaMetrics, because `victoria-metrics-alert` has one. It asks who the operator is, and not whether another package ships the alert. `node-exporter` solves the same problem with an option, `metrics.hostAlerts`, which the user must remember to turn off.

A package that ships an alert could list its name in `out.alerts`, and `prometheus-default-rules` could leave those out. That changes which alerts some clusters have and removes an option of a stable package, so it needs change records.
