+++
kind = "error"
cli = ["kix deploy"]
id = "K0073"
permanent = true
+++
On a cluster with one node, set `cluster.capabilities.multiNode = false;` in its definition. The `k3s`, `kubeadm`, `talos`, `rke2`, and `openshift` flavors leave it unset. `kix deploy` now stops with `[K0073]` before it applies anything when the definition leaves `multiNode` unset and the cluster has one node that pods can run on (a node with a `NoSchedule` or `NoExecute` taint other than a `node.kubernetes.io/` one does not count; a cordoned node does). With `multiNode` unset, Kix assumes several nodes and keeps the replicas of each set on separate nodes, so on one node every replica but one waited `Pending` and the deploy failed when readiness timed out. When the account may not list nodes, the deploy goes on with a note.
