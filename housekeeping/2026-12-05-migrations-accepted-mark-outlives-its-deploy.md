# 2026-12-05 · `cli/kix/src/cluster/activation/mod.rs` · The `kix.run/migrations-accepted` mark stays "true" on Active and Superseded records.

The mark accepts data loss for one handoff only, but nothing removes it once that deploy ends. A person who reads the record later sees an acceptance that no longer applies. Only the `deploys` test in `LivePlan::sweep` (`cli/kix/src/plan/live.rs`) stops a repair of the current record from reading it as accepted, so a new reader of the mark that misses that test would delete data nobody accepted. Clearing the mark when the deploy finishes would make the record say what is true.

The mark also covers the whole record, not the plan the person saw. The operator plans the record's build again when it deploys, so a deploy it starts or resumes later can hold a replace that loses data and that nobody saw, and the mark accepts it.
