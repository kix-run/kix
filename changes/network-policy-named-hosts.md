+++
kind = "added"
library = ["networkPolicy.namedHosts"]
+++
The new cluster option `networkPolicy.namedHosts` limits pods to the host of each store, mail server, or other service outside the cluster that their instance names, such as the host of an `s3Bucket` or `smtp` import, or the endpoint of a `cnpg-cluster` backup. It is off by default, so policies still allow every address on the service's port. With Cilium, first check that `sysctl net.ipv4.conf.all.src_valid_mark net.ipv4.conf.default.src_valid_mark` prints `0` twice on every node, because otherwise these pods lose DNS. A standard `NetworkPolicy` (GKE and EKS) cannot name a host, so there the option changes nothing.
