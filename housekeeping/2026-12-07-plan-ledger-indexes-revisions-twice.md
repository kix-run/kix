# 2026-12-07 · `cli/kix/src/plan/decide.rs` · The plan's `Ledger` builds two indexes of the same revisions.

`Ledger::of` fills `named` (each revision entry with the record's `Role`)
and `applied` (an `AppliedHashes` over the same records and revisions).
`Ledger::applied_by` now asks `AppliedHashes::written_by`, which `kix status`
also uses to count the objects a stopped deploy still holds. `Ledger::unfinished`,
`left_by_degraded`, and `names_unapplied` still read `named`. Two indexes of
one set of revisions can drift apart, for example if one of them later skips
a record the other keeps. Moving the role-based questions onto
`AppliedHashes` (it would need to know each record's role) would leave one
index and one owner for "which record wrote this object".

Two more differences come from this change and the indexes it touches:

- `AppliedHashes::of` reads every revision `RevisionMap::names()` returns,
  which includes `kept_orphans`. The old `Ledger::applied_by` read `named`,
  where a stopped record's kept-orphans revision is left out. A stopped
  record with a kept-orphans revision can now label an `AppliedByRecord`
  write that it did not label before. This is rare, because a stopped
  record seldom has one.
- With `kix status --package`, `summary.stopped_deploys` still counts the
  whole Kix cluster, as `summary.failed_deploys` already does. A deploy
  record is not scoped to one package, so the count does not narrow.
