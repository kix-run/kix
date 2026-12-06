+++
kind = "error"
id = "K7858"
library = ["k8sVersion"]
+++
Upgrade clusters running Kubernetes 1.29 or older to Kubernetes 1.30 or newer before upgrading Kix, or stay on Kix 0.11 or older for those clusters. Kix now requires Kubernetes 1.30 or newer because it uses only aggregated API discovery to find a cluster's resource types. A cluster definition whose `k8sVersion` is older than 1.30 fails to build with `[K7858]`, so `kix check` reports it. When a Kix command or the Kix operator connects to a cluster, it reads the Kubernetes version and stops with `[K7858]` (naming the version found) if the cluster is older than 1.30. Kix also stops with `[K7858]` if the API server does not serve aggregated API discovery, such as when aggregated discovery is turned off on the API server or a proxy in front of it strips the `Accept` header.
