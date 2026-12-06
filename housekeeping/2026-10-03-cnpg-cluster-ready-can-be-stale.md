# 2026-10-03 · `kix/packages/cnpg-operator` · A CNPG Cluster can report Ready from the previous spec right after a change.

Declared readiness now waits for `observedGeneration` to catch up, but CNPG
writes no `observedGeneration` on the Cluster's `Ready` condition or in its
status. After a spec change, `kix apply` can treat a Cluster as ready before
the operator has reconciled it, so consumers roll against the old state. The
fix needs a different signal, for example `status.phase` together with
`status.currentPrimary`, or an upstream change.

Seen again on 2026-12-06 on kind, with a concrete cost. Changing an
extension image in `cnpg-cluster`'s `extensions` (pgvector 0.8.4 to 0.8.5)
made the deploy read the Cluster as ready at once. The Database then went
in, and `ALTER EXTENSION vector UPDATE TO '0.8.5'` failed until the
instance pod restarted on the new image about three minutes later. Kix's
180-second idle budget ran out first, so the deploy failed and skipped the
Database's consumers. The operator finished the update by itself, and a
second `kix deploy` completed. The docs and the `extensions` option tell
users to run the deploy again. A readiness signal that waits for the
operator to roll the pods would remove that step.
