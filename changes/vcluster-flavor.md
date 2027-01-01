+++
kind = "added"
library = ["kix.flavors.vcluster"]
+++
`kix.flavors.vcluster` is a flavor for a cluster definition that deploys into a vCluster virtual cluster, such as one the `vcluster` package runs. Set `cluster.flavor.vcluster.networkPolicySync = true` when the virtual cluster copies NetworkPolicies to its host, and `cluster.flavor.vcluster.storageClassName` to the host's StorageClass that volumes use by default.
