# 2026-12-18 · `cli/kix/src/cluster/watchdog.rs` · The waiting line names `--timeout` as the budget, which is not the budget the wait runs against.

`describe_wait` prints `<since>s of <budget>s`, and the JSON log's `waiting.budget` carries the same number. The budget comes from `Progress::set_readiness_budget(config.timeout)` (`scheduler/mod.rs`), one value for every node. `wait_for_ready` gives a Deployment, StatefulSet, or DaemonSet with `spec.minReadySeconds` a larger idle budget and hard ceiling, so a wait on `minReadySeconds: 400` reads "250s of 180s" and then goes on. The same line already compares the total time in the phase with an idle budget that progress resets, so "of" can be passed without a timeout on any kind.

Options: (a) let the readiness wait report the budget it runs against through `on_status` or a new callback, and show that per node; (b) show the idle time beside the idle budget instead of the total time; (c) drop the budget from the line.
