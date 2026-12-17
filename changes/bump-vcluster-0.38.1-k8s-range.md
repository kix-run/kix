+++
kind = "changed"
packages = ["experimental/vcluster"]
+++
`vcluster` now records the host Kubernetes versions upstream supports, 1.34 to 1.36, from the compatibility matrix on vCluster's lifecycle policy page. Kix warns when a cluster's `k8sVersion` is outside that range, and still builds it.
