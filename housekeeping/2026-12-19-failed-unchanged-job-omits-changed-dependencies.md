# 2026-12-19 · `cli/kix/src/cluster/scheduler/node.rs` · A failed unchanged Job does not name the objects the deploy changed.

When the deploy changed an object that an unchanged Job depends on, and that Job's last run failed, `check_unchanged_job` reports "unchanged since its last run, which failed" without the `unchanged_sentence` that every other unchanged object gets. The reader is not told which changed objects the Job depends on. Other unchanged objects go through `check_unchanged`, which appends it.
