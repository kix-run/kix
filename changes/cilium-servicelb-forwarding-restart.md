+++
kind = "note"
packages = ["experimental/cilium"]
+++
On `k3s` clusters that use ServiceLB and the `cilium` package, `cilium` now sets `socketLB.hostNamespaceOnly = true` by default. Unless your instance already sets that value, the first deploy after upgrading updates Cilium's ConfigMap and restarts the Cilium operator and the Cilium agent on every node once. If a node holds an L2 announcement, that IP address moves to another node when its agent restarts.
