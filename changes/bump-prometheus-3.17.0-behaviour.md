+++
kind = "changed"
packages = ["experimental/prometheus"]
+++
Prometheus 3.17.0, which `prometheus` now runs, changes four things a query, rule, or relabel config can see. Kubernetes service discovery again fills `__meta_kubernetes_service_loadbalancer_ip` only from a Service's `spec.loadBalancerIP`, as before 3.15. To read the addresses in `status.loadBalancer.ingress`, use the new `__meta_kubernetes_service_loadbalancer_ips` label. The experimental PromQL function `info` refuses an empty label selector, so write `info(v)` instead of `info(v, {})`. Alerts and the `ALERTS` and `ALERTS_FOR_STATE` series no longer carry `__type__` or `__unit__` labels, even when a rule sets them. A relabel rule that writes a fixed `replacement` to `__type__` must name an OpenMetrics metric type.
