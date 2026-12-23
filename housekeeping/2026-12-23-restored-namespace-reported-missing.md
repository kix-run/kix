# 2026-12-23 · `cli/kix/src/cluster/inventory.rs` · After a Velero restore, `kix status` says that a Namespace is missing although it exists.

Velero creates the Namespace again with Kix's labels, but without an entry of
Kix's field manager in `managedFields`. `partition_sweep` then counts it as a
copy, and `observe.rs` reports the recorded object as missing. The other
restored objects keep their entry and are reported correctly. The line also
lists every object in the namespace as needing it, which reads like an outage.
The next `kix deploy` corrects it. Status could say that the object exists and
that Kix did not write it. Seen twice on a live EKS cluster.
