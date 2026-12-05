+++
kind = "silent"
+++
Update scripts and `kubectl` queries that select `kix.run/derived=true`, such as `kubectl get ciliumnetworkpolicy -l kix.run/derived=true`. Select `kix.run/policy-type` instead to match policies with values such as `default-deny`, `scrape`, `caller-ingress`, or `operator-managed-workload`. Basic per-workload ingress and egress policies carry neither label.

Kix no longer puts `kix.run/derived: "true"` on generated network policies. Nothing in Kix read that label. On the first deploy after upgrading, Kix reapplies every generated network policy once to remove it.
