+++
kind = "changed"
packages = ["victoria-metrics-agent", "victoria-metrics-alert", "victoria-metrics-cluster"]
+++
vmagent 1.159.0 has two new flags, both off by default, that you can set in `extraArgs` on the `victoria-metrics-agent` instance. `promscrape.normalizeLeAndQuantileLabels` writes `le` and `quantile` label values the way Prometheus 3 does, such as `le="1.0"` instead of `le="1"`. `streamAggr.labelsCleanupWindow` removes labels that stream aggregation has not seen for the time you set (at least `10m`), so memory no longer grows with labels that change often. All VictoriaMetrics components also report the node's limit on memory-mapped areas per process as `vm_max_map_count`.
