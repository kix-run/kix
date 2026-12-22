+++
kind = "silent"
library = ["kix.flavors.kind", "kix.flavors.k3s", "kix.flavors.rke2"]
+++
If you use network policy (`networkPolicy.enable = true`) and configured CoreDNS in `kube-system` to connect to servers outside the cluster on TCP port 443, for example to forward queries over DNS-over-HTTPS, add a `networkPolicy.platformIntents` entry that allows it before you upgrade. The `kind`, `k3s`, and `rke2` flavors no longer open that port for CoreDNS. They still let CoreDNS reach the Kubernetes API server and any DNS server outside the cluster on port 53. If you set `cluster.roles.dns.binding = "absent"`, these flavors now add no network policy rules for CoreDNS. Kix's `coredns` package supplies its own rules, so it needs no change. If you run another CoreDNS in `kube-system` with that setting, add `networkPolicy.platformIntents` entries for it.
