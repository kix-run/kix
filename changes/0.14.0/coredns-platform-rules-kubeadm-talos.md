+++
kind = "fixed"
library = ["kix.flavors.kubeadm", "kix.flavors.talos"]
+++
When `networkPolicy.enable = true`, the `kubeadm` and `talos` flavors now add network policy rules for the CoreDNS that the platform installs in `kube-system`. Before, with the default settings, Cilium blocked CoreDNS from reaching the Kubernetes API server and from answering queries, so cluster DNS failed.
