+++
kind = "error"
packages = ["experimental/prometheus-default-rules", "experimental/prometheus-operator"]
id = "K6305"
permanent = true
+++

On a cluster with standard `NetworkPolicy` objects, such as GKE or EKS, a build that scrapes the kubelets or control plane components now stops with an error when `cluster.network.nodeCidrs` is empty. Without the node ranges, the network policy blocked these scrapes. Set `cluster.network.nodeCidrs` to the address ranges of the cluster's nodes. To build without these scrapes, set `monitors.<component>.enabled = false` in `prometheus-default-rules` for `kubelet`, `etcd`, `kubeControllerManager`, `kubeScheduler`, and `kubeProxy`. Clusters with Cilium do not need it.
