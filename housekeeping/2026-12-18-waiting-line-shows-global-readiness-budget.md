# 2026-12-18 · `cli/kix/src/cluster/watchdog.rs` · The waiting line compares the total wait with `--timeout`, which limits only the time without progress.

`describe_wait` prints `<since>s of <budget>s`, and the JSON log's `waiting.budget` carries the same number. The budget comes from `Progress::set_readiness_budget(config.timeout)` (`scheduler/mod.rs`), one value for every node. `wait_for_ready` restarts that budget on every change of progress, and starts it late while ready pods wait out `spec.minReadySeconds`. So a wait on `minReadySeconds: 400` reads "250s of 180s" and then goes on, and any wait that keeps making progress can pass "of" too.

Options: (a) let the readiness wait report the time it has left through `on_status` or a new callback, and show that per node; (b) show the idle time beside the budget instead of the total time; (c) drop the budget from the line.
