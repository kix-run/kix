+++
kind = "changed"
packages = ["victoria-metrics-operator"]
+++
No action is needed. The `victoria-metrics-operator` `ClusterRole` no longer grants `get`, `list`, and `watch` on `ingresses` in the `extensions` API group (permissions on `ingresses` in `networking.k8s.io` are unchanged). Kubernetes 1.22 removed the `extensions` API group, and VictoriaMetrics Operator v0.76.0 does not read it or grant it to `vmagent` or `vmsingle`.
