# 2026-12-06 · `cli/kix/src/cluster/readiness/terminal.rs` · The deploy reports every failed Job as `JobBackoffExceeded`, even one that a `podFailurePolicy` failed on its first try.

`classify_workload_terminal` maps any `Failed` condition on a Job to
`TerminalReason::JobBackoffExceeded`. A Job that a `podFailurePolicy`
rule failed at once (the `stackgres-database` bootstrap Job when an
extension version is outside its range) then prints "FAILED:
JobBackoffExceeded: Job condition Failed: PodFailurePolicy: ...". A reader
thinks the Job retried until its limit, which it did not. The condition's
own reason (`PodFailurePolicy`, `DeadlineExceeded`, `BackoffLimitExceeded`)
is the accurate label.
