+++
kind = "added"
library = ["kix.flavors.vcluster"]
+++
`kix.flavors.vcluster` is a flavor for a cluster definition that deploys into a vCluster virtual cluster, such as one the `vcluster` package runs. Set `cluster.flavor.vcluster.networkPolicySync = true` when the virtual cluster copies NetworkPolicies to its host, and `cluster.flavor.vcluster.storageClassName` to the host's StorageClass that volumes use by default. It sets `cluster.capabilities.podOwners = false`, so node drains on the host end, and warns when two budgets have the same selector, as for two instances of one name in two namespaces: on the host, no pod of either can then be evicted. It also warns about a budget with an empty selector, which on the host covers the pods of every namespace.
