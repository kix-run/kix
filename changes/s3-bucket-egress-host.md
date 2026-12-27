+++
kind = "added"
library = ["kix.contracts.s3Bucket", "kix.operandPolicy"]
+++
An `s3Bucket` import can set `out.egress = "host"`, so that the network policies of the packages that use the bucket allow only the addresses of its host. By default they allow any address on the bucket's port. With Cilium, first check that `sysctl net.ipv4.conf.all.src_valid_mark net.ipv4.conf.default.src_valid_mark` prints `0` twice on each node, because otherwise these applications lose DNS. A standard `NetworkPolicy` (GKE and EKS) cannot name a host and still allows any address outside the cluster. In a package, `kix.contracts.s3Bucket.helpers.egress` returns the rules, and `kix.operandPolicy` takes them as `worldPorts` and `egressIntents`.
