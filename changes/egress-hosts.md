+++
kind = "added"
library = ["kix.operandPolicy"]
packages = ["experimental/cilium"]
+++
Network rules have a new egress target, `to = "hosts"`, which allows only the DNS names in `hosts`, such as `{ to = "hosts"; hosts = [ "api.example.com" "*.storage.example.com" ]; ports = [ { port = 443; } ]; }`. Use it in `meta.network.intents`, in a platform intent, or with `kix.operandPolicy` for software that calls a fixed set of outside services. With Cilium, Kix writes `toFQDNs` and the DNS rule that Cilium needs to learn the addresses. A standard `NetworkPolicy` (GKE and EKS) cannot name a host, so there the rule allows every address outside the cluster on its ports, and `security.noWidenedNetworkPolicy` reports `hosts-any-address` at `info`.
