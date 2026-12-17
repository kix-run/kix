+++
kind = "error"
id = "K7858"
library = ["k8sVersion"]
permanent = true
+++
Upgrade clusters on Kubernetes 1.29 or older to Kubernetes 1.30 or newer (and update `k8sVersion` if set) before upgrading Kix, or stay on Kix 0.11 or older for those clusters. Kix now requires Kubernetes 1.30 or newer because it uses aggregated API discovery to find a cluster's resource types. Setting `k8sVersion` below 1.30 fails the build with `[K7858]`, so `kix check` catches it before deploy. Kix commands and the Kix operator also check the cluster's Kubernetes version on connect and stop with the same error (naming the version found) if it is older than 1.30. They stop with `[K7858]` as well if `/api` or `/apis` does not return aggregated discovery, such as when aggregated discovery is turned off on the API server or a proxy in front of it strips the `Accept` header.
