+++
kind = "added"
packages = ["experimental/prometheus-default-rules", "experimental/prometheus-operator-ref", "victoria-metrics-operator"]
+++

`prometheus-default-rules` also works with `victoria-metrics-operator`, when you set `deps.prometheusOperator` to that instance. It then reads the kubelets through VMNodeScrapes, and leaves out the `Watchdog` alert, which `victoria-metrics-alert` already has. Both VictoriaMetrics providers have the builder `out.mkVMNodeScrape`.
