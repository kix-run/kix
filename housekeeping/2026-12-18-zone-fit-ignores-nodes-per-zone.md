# 2026-12-18 · `kix/lib/eval/availability.nix` · K1040 counts zones but not the nodes in each.

At `zone` with `replicasPerDomain.count = 2`, each zone also holds at most one
replica per node, so a zone with one node holds one replica, not two. K1040
multiplies the per-zone count by the number of declared zones, because the
build knows the zones but not how many nodes each has. `kix deploy` now
warns with the real total from the live nodes. If the cluster ever declares
nodes per zone, K1040 could use the same sum.
