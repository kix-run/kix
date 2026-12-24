+++
kind = "added"
packages = ["experimental/karpenter", "experimental/karpenter-node-pool"]
+++
`packages.experimental.karpenter` installs Karpenter 1.15.5, which starts and removes EC2 nodes on an Amazon EKS cluster, and each instance of `packages.experimental.karpenter-node-pool` describes one kind of node as a NodePool and an EC2NodeClass. `out.iamPolicies` on the `karpenter` instance holds the IAM policies the controller's role needs. When you remove a node pool, `kix deploy --prune` waits until its EC2 instances are gone, and it deletes the controller last.
