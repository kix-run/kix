+++
kind = "error"
id = "K6080"
permanent = true
packages = ["experimental/otel-collector"]
+++
`otel-collector` refuses the components it has no Kubernetes permissions for under each name OpenTelemetry Collector gives them. The build now also fails, with `[K6080]`, for `processors.k8s_attributes`, `receivers.kubelet_stats`, and `receivers.k8sobjects` in `settings`. Before, only their other names (`k8sattributes`, `kubeletstats`, `k8s_objects`) failed, and a collector that used the new ones without permissions of your own never became ready. For `k8s_attributes`, set `kubernetesAttributes.enabled = true`, which also grants the permissions. For `k8sobjects`, set `events.enabled = true`, which allows Kubernetes Events only. Remove `kubelet_stats`, or if you add the permissions yourself in `partsOverlays`, replace the `configMap` part there too. A component that does not use the ServiceAccount, such as `k8s_attributes` with `passthrough = true` or `kubelet_stats` with a certificate, is no longer refused.
