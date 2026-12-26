+++
kind = "changed"
+++
On the `eks` flavor, `kix check -v` now reports (`own-node-open`) that the Amazon VPC CNI does not apply `NetworkPolicy` rules to traffic between a pod and the node it runs on: a pod can connect to every port of its own node, and through a `NodePort` on that node to pods there that no rule allows it to reach. The traffic itself has not changed. The first deploy after the upgrade updates the `kix.run/network-policy-widened` annotation on every generated `NetworkPolicy`.
