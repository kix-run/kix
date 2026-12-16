+++
kind = "changed"
packages = ["victoria-metrics-operator"]
+++
No configuration changes are needed. The `victoria-metrics-operator` `ClusterRole` no longer includes a rule for `configmaps/status`. Kubernetes `ConfigMap` resources have no `status` subresource, so that rule granted no permissions and the operator's effective permissions do not change.
