+++
kind = "added"
packages = ["experimental/cilium"]
+++
`networkPolicy.namespaces` limits generated network policy to the namespaces it lists, so a cluster that already runs workloads can adopt it one namespace at a time. Other namespaces build as they do with `networkPolicy.enable = false`, and pods in the listed namespaces keep their rules for traffic to and from the rest of the cluster. While the list is set, the `cilium` instance keeps Cilium's `policyEnforcementMode` at `"default"`, so Cilium does not block pods that no policy selects.
