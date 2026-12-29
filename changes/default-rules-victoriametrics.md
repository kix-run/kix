+++
kind = "added"
packages = ["experimental/prometheus-default-rules", "experimental/prometheus-operator", "experimental/prometheus-operator-ref", "victoria-metrics-operator"]
+++

`prometheus-default-rules` also works with `victoria-metrics-operator`, when you set `deps.prometheusOperator` to that instance. It then reads the kubelets through VMNodeScrapes, and leaves out the `Watchdog` alert, which `victoria-metrics-alert` already has. Both VictoriaMetrics providers publish these through `out.mkKubeletScrapes`, and `prometheus-operator` publishes its ServiceMonitor under the same name. A list in `monitors.kubelet.endpoint.relabelings` keeps the `job` and `namespace` labels that the rules need.
