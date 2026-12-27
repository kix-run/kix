+++
kind = "added"
library = ["kix.contracts.smtp"]
+++
An `smtp` import can set `out.egress = "host"`, so that the network policies of the applications that send mail through it allow only the addresses of `out.host`. By default they allow any address on the server's port. With Cilium, first check that `sysctl net.ipv4.conf.all.src_valid_mark net.ipv4.conf.default.src_valid_mark` prints `0` twice on each node, because otherwise these applications lose DNS. A standard `NetworkPolicy` (GKE and EKS) cannot name a host and still allows any address outside the cluster.
