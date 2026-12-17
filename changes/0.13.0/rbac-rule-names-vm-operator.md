+++
kind = "changed"
packages = ["victoria-metrics-operator"]
+++
No configuration changes are needed. The `victoria-metrics-operator` `ClusterRole` no longer grants access to `configmaps/status`. Kubernetes `ConfigMap` resources have no `status` subresource, so the operator's permissions do not change.
