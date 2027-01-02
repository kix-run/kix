+++
kind = "fixed"
packages = ["experimental/zfs-localpv"]
+++
Kubernetes sees the free space of each node's ZFS pool again after the controller of `zfs-localpv` rolls out. Before, the `CSIStorageCapacity` objects of the old rollout kept the numbers they had, because Kubernetes refuses a second owner for them. A pod with a new volume could then wait with `node(s) did not have enough free storage`, or go to a node without room. The controller's Deployment now keeps no old ReplicaSets, so its old objects go and it makes new ones.
