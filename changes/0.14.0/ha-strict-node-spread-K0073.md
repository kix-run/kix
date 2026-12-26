+++
kind = "error"
cli = ["kix deploy"]
id = "K0073"
permanent = true
+++
On a single-node cluster, set `cluster.capabilities.multiNode = false;` in the cluster definition (the `k3s`, `kubeadm`, `talos`, `rke2`, and `openshift` flavors leave `multiNode` unset). `kix deploy` now stops with `[K0073]` before applying any resources when `multiNode` is unset and the cluster has only one usable node (cordoned nodes and nodes with `node.kubernetes.io/` taints count; nodes with other `NoSchedule` or `NoExecute` taints do not). When `multiNode` is unset, Kix assumes multiple nodes and places replicas on separate nodes; previously, deploying to a single-node cluster left extra replicas `Pending` until readiness timed out. If the Kubernetes account lacks permission to list nodes, Kix prints a note and continues the deploy.
