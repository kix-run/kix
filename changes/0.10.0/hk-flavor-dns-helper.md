+++
kind = "fixed"
+++
In every built-in flavor, `platform-dns` now imports the cluster's DNS Service instead of the DNS Deployment, so `out.name` and `out.fqdn` both name that Service (previously, `out.name` held the Deployment name while `out.fqdn` pointed to the Service). On `kix.flavors.rke2`, `out.name` and `out.fqdn` now point to `rke2-coredns-rke2-coredns`, the DNS Service RKE2 creates, instead of `coredns` and `kube-dns`. When `platform-dns` is used, `kix deploy` now waits until the DNS Service has at least one ready endpoint before deploying workloads that depend on DNS.
