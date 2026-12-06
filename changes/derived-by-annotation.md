+++
kind = "note"
state = true
+++
No action is needed. Network policies and `PodDisruptionBudget` resources that Kix generates automatically now carry the `kix.run/derived-by` annotation, set to `"netpol"` or `"availability"` (or the hook name for custom `hooks.*` processors). On the first deploy after upgrading, Kix updates each of these resources once to add the annotation; no other live objects change, and no pods restart. Validation check 12 (`validation.networkPolicySelectsPods`) now uses `kix.run/derived-by` to identify Kix-generated network policies instead of skipping policies attached through internal workload attributes.
