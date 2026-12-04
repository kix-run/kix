# 2026-11-25 · `cli/kix/src/cluster/readiness/deletion.rs` · After a stuck delete in `kix rollback --prune`, Kix says to run the same command again, which rolls back one deploy further.

`stuck_explanation` gives every CLI prune path the text "Run the same command
again later". For `kix deploy --prune` that is right. For `kix rollback --prune`
the rollback target is now the Active record, so running `kix rollback` again
picks the next older deploy and rolls the cluster back further. `DeletePath`
does not know whether a deploy or a rollback made the delete, so the message
cannot tell them apart. For a rollback, the right advice is `kix gc`.

The `Recreate` and `Apply` paths say "run the command again" too, which has the same problem after a rollback. `Runner::Cli` covers both commands, and the scheduler learns the runner from `SchedulerConfig::names_flags`, a bool. Option: replace `names_flags` with a runner that names the command (deploy, rollback, operator) and give each its own advice; what a rollback should advise for a recreate is still open.
