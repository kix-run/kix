+++
kind = "added"
packages = ["experimental/cilium"]
+++
Existing clusters need no changes. Set `networkPolicy.namespaces` to a list of namespaces to generate network policies only in those namespaces when `networkPolicy.enable = true`, so you can roll out network policy on a running cluster one namespace at a time. Kix writes no default-deny or pod policies in other namespaces, while pods in listed namespaces still get allow rules for connections to and from unlisted namespaces. When `cilium` configures Cilium, setting `networkPolicy.namespaces` keeps `policyEnforcementMode` at `"default"` (unless `values.policyEnforcementMode` overrides it), so Cilium enforces rules only on pods selected by a policy.
