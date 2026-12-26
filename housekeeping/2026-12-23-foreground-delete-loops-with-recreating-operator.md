# 2026-12-23 · `cli/kix/src/cluster/graph.rs` · A foreground delete never ends when the operator makes the owned objects again.

`DeleteOrder::propagation` deletes a custom resource whose kind names a
`controller` in the foreground. The Ceph CSI operator v1.1.1 does not look at
`deletionTimestamp`, so it created the pods of a `Driver` again each time
Kubernetes deleted them, until someone removed the `foregroundDeletion`
finalizer. `rook-ceph-operator` avoids this by declaring the kind with
`controller = null`. Another package finds out only on a cluster, and
`controller` cannot say how its objects must be deleted.
