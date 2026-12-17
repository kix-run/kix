# 2026-12-07 · `cli/kix/src/plan/` · A plan cannot tell whether its deploy writes state older Kix cannot read.

The `Kix version:` warning of `kix plan` and `kix deploy` can say only that older minor versions lose deploy, rollback, and gc, the block in `kix::cluster::stops`. It cannot say that older Kix will also fail `kix plan`, because the planner does not record the `spec.format` of the revisions it read (`cli/kix/src/cluster/revision/spec.rs`, `FORMAT`). Only `kix upgrade` knows, from change records with `older-cannot-read`.
