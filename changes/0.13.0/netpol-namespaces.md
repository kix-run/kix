+++
kind = "added"
packages = ["experimental/cilium"]
+++
Existing clusters need no changes. To roll out network policy one namespace at a time, set `networkPolicy.namespaces` to a list of namespaces when `networkPolicy.enable = true`. Kix then generates default-deny and pod policies only in the listed namespaces. Pods there still get allow rules for traffic to and from other namespaces. When Kix configures Cilium through `cilium`, setting `networkPolicy.namespaces` keeps Cilium's `policyEnforcementMode` at `"default"` (unless `values.policyEnforcementMode` overrides it), so Cilium enforces policies only on pods that a policy selects.
