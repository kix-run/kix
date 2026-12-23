# 2026-12-23 · `cli/kix-operator` · The operator reports an object it pruned as `ResourceReady`.

A finished delete reaches the observers as `Verdict::Ready` with `TransitionKind::Delete`. `node_event` in `src/k8s_events.rs` does not read the kind, so the Event says `ResourceReady` and names the object that is now gone. `OperatorObserver` in `src/observer.rs` writes `Resource ready` with `kind="delete"`. The CLI says `deleted` for the same event (`delete_line` in `kix-cli/src/commands/deploy_log.rs`).
