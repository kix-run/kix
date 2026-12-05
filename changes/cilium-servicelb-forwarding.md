+++
kind = "fixed"
packages = ["experimental/cilium"]
library = ["cluster.network.loadBalancerForwardsFromPods", "kix.flavors.k3s"]
+++
On `k3s` clusters using ServiceLB and the `cilium` package with kube-proxy replacement, `LoadBalancer` Services are now reachable on every node IP address without extra configuration. ServiceLB pods forward traffic by rewriting packet destinations to the Service's cluster IP inside their own network namespace, bypassing `connect()` where Cilium's socket-level load balancer translates Service addresses. A new cluster option, `cluster.network.loadBalancerForwardsFromPods` (default `false`), marks clusters whose load balancer forwards traffic from pods this way, and `kix.flavors.k3s` enables it while `cluster.roles.loadBalancer.binding` is `"exclusive"` (ServiceLB). When `cluster.network.loadBalancerForwardsFromPods` is `true`, the `cilium` package sets `socketLB.hostNamespaceOnly = true` so Cilium translates Service addresses per packet for pod traffic. To keep socket-level load balancing inside pods, set `values.socketLB.hostNamespaceOnly = false` on the `cilium` instance.
