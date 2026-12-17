+++
kind = "changed"
packages = ["victoria-metrics-operator"]
+++
The `victoria-metrics-operator` ClusterRole no longer grants read access to `ingresses` in the `extensions` API group. Kubernetes 1.22 removed that group, and the operator at this release neither reads it nor grants it to vmagent or vmsingle. You do not need to change anything.
