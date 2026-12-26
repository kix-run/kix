# 2026-12-26 · `cli/kix/src/cluster/inventory.rs` · A Namespace that moves to another Kix cluster keeps the old cluster's fields.

Kix cluster `a` stops deploying a Namespace and Kix cluster `b` starts to.
The `a` deploys that follow never give up their fields on it, so `b` cannot
change a label that `a` set: the deploy stops with K5636, which says that `a`
"also deploys it". `a` does not. Deploying `a` again does not help, and the
only way out is to edit `metadata.managedFields` by hand.

`split_by_lookup` puts every kind that `never_pruned` names on the prune list
before it asks whether another Kix cluster deploys the object. `releases_of`
reads only the shared list, so a Namespace is never released. The code path is
the same for a CustomResourceDefinition; only a Namespace was tried.

Seen with 0.15.1-nightly.202612260957 on a kind cluster: `a` deploys a
Namespace with `podSecurity = "baseline"`, `a` drops it, `b` deploys it with
the same value, `a` deploys once more, `b` sets `"restricted"`.
