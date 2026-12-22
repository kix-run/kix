+++
kind = "silent"
packages = ["experimental/cilium"]
+++
Cilium 1.20.6, which `cilium` now installs, rejects a CiliumNetworkPolicy or CiliumClusterwideNetworkPolicy that sets `endPort` next to a named `port` (such as `port: http`), or an `endPort` lower than `port`. Cilium 1.20.5 accepted both. Cilium does not enforce a rejected policy, so traffic that only this policy allowed is blocked, and traffic that only this policy blocked is allowed. Before you upgrade, check the policies you wrote yourself: remove `endPort` where `port` is a name, and correct ranges that end below their start. The policies Kix generates do not use `endPort`. After you upgrade, `kubectl get ciliumnetworkpolicies,ciliumclusterwidenetworkpolicies -A` shows `False` in the `VALID` column for each rejected policy.
