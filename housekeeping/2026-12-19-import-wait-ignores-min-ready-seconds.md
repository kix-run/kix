# 2026-12-19 · `cli/kix/src/cluster/readiness/imports.rs` · The wait for an imported workload gives `spec.minReadySeconds` no extra time.

`wait_for_import_target` now waits for an imported Deployment, StatefulSet, or DaemonSet to have available pods, through `check_readiness`. It stops after `--timeout` in total, with no idle timer, so it never starts the timeout late for pods waiting out `minReadySeconds` as `wait_for_ready` does. An imported workload in the middle of a rollout with `minReadySeconds` close to `--timeout` can time out where the ready count used to pass.
