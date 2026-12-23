# 2026-12-23 · `cli/kix/src/cluster/readiness/deletion.rs` · `[K2794]` does not show why a controller refuses a deletion.

Rook writes the reason in the resource's status, as a condition such as
`PoolDeletionIsBlocked` with the message "pool ... contains images or
snapshots and cannot be deleted". Kix prints only the finalizer's name and says
that the controller "may be failing to remove the finalizers", so the reader
looks for a fault in the operator. The conditions have no common name across
operators. The message also says that the object starts empty when it is created
again after its finalizer was removed. A Ceph pool keeps its data.
