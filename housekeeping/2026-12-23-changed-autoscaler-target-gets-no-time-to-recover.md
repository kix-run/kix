# 2026-12-23 · `cli/kix/src/cluster/scheduler/plan.rs` · A workload that has already failed gets no time to recover from the autoscaler change that repairs it.

A deploy that changes an autoscaler applies it at once and checks the unchanged
workload it scales. A workload that is only short of pods has the whole wait to
recover. One in a crash loop, or with a rollout past its progress deadline, is
reported as failed at the first read, although the new autoscaler may repair it.
The deploy then fails, the autoscaler is applied all the same, and the next
deploy passes.

When something a workload depends on changes, the wait gives such a workload
time to restart (`inputs_changed`, `Restarts`). An autoscaler is not a
dependency of the workload, and the messages say "the changed objects it depends
on".

Options:

1. Pass the changed autoscaler to its target as a changed input, and give the
   messages wording that is true for both. Recommended if a user meets this.
2. Leave it.
