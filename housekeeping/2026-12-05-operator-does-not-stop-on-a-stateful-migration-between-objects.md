# 2026-12-05 · `cli/kix/src/plan/live.rs` · The operator stops on a replace that deletes data, and not on a stateful migration between two objects.

`LivePlan::sweep` asks `migrate::refused` about the replaces that lose data. It never calls `detect_migration_pairs`, because it has no old build to compare. A build that removes a data-holding object from a stateful package and adds another in its place is therefore deployed by the operator with no stop. The stop for that case exists only in the CLI, before the handoff.
