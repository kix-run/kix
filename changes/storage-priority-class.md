+++
kind = "added"
packages = ["experimental/mayastor", "experimental/zfs-localpv"]
+++
`mayastor` and `zfs-localpv` take an optional `priorityClass` dependency, which sets the PriorityClass of all their pods. Wire it with `deps.priorityClass = ref.<namespace>.<instance>`. Without it, they use `system-node-critical` and `system-cluster-critical` as before, and Kubernetes evicts pods of lower priority when a storage pod comes back to a full node. With a `priority-class` instance that sets `preemptionPolicy = "Never"`, it evicts none, and the storage pod waits for room.
