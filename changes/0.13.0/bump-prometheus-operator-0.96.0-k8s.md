+++
kind = "error"
packages = ["experimental/prometheus-operator"]
id = "K5992"
permanent = true
+++
`prometheus-operator` now requires Kubernetes 1.29 or later, and Kix stops the build with `[K5992]` on an older `k8sVersion`. The v0.96.0 Alertmanager CRD has a validation rule that uses the CEL quantity library, and the apiserver of Kubernetes 1.28 or older refuses the CRD. Move the cluster to Kubernetes 1.29 or later before you upgrade, or stay on a Kix release with prometheus-operator v0.95.2.
