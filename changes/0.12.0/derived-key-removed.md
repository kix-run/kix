+++
kind = "error"
id = "K7220"
library = ["kix.keys.derived"]
remove-in = "0.13"
removed = true
+++
Remove uses of `kix.keys.derived` from your Kix packages. Where you need the `kix.run/policy-type` label key, use `kix.keys.policyType` instead. Basic per-workload ingress and egress policies do not carry `kix.run/policy-type`.

`kix.keys.derived` was removed because Kix no longer puts `kix.run/derived: "true"` on generated network policies. Packages that read `kix.keys.derived` now fail evaluation with an error starting with `[K7220]`.
