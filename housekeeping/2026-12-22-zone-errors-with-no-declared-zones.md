# 2026-12-22 · `kix/lib/core/availability.nix` · An operator-run package at `zone` on a cluster with no declared zones gets advice that does not help.

Set `availability = "zone"` on an instance such as `cnpg-cluster` or
`percona-mongodb-cluster`, on a cluster with `cluster.capabilities.availabilityZones =
[ ]` (the `kind` flavor's default). The build fails with two problems:

- `[K3077]` says to remove custom placement from `extraReplset`, although the
  instance sets none.
- `[K1040]` says to "Lower the replica count to 0 or fewer".

With two zones declared, `[K1040]` says "2 or fewer". `percona-mongodb-cluster` does
not accept 2 (its `replicas` is 1, 3, 5, or 7), so the only value left is 1,
which has no failover. The error also names `extraReplset` instead of
`replicas`.

With zones declared and `multiNode = false`, only `[K3077]` is left, with the
same advice. The cause in both cases is the cluster's capabilities:
`kix.availability.spreadConstraints` writes no zone limit for them, and
`operandProblems` then reports the missing limit as if the package or the user
had removed it. `operandProblems` could report the missing capability first
and leave the other two out.
