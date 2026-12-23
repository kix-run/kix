# 2026-12-23 · `cli/kix/src/plan/live.rs` · One object the operator must not repair stops the drift repair of the whole cluster.

`LivePlan::sweep` returns `LivePlanError::DataLoss` for the whole run when one
object would lose its data or go back to an older version. After a failed
upgrade by the operator, that is every repair until someone deploys again, so
drift on all other objects stays too. The operator logs the refusal every 30
seconds and emits no Event for it, so `kubectl describe` does not show it.
