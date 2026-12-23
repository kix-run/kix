# 2026-12-23 · `kix/lib/eval/availability.nix` · An autoscaler whose maximum exceeds the zones builds without a word, and its last pods stay Pending.

At availability `zone`, a Deployment that leaves `spec.replicas` to an
autoscaler gets a limit of one pod per zone. With three zones and
`maxReplicas = 4`, the fourth pod can never be scheduled. A fixed count of 4
is refused for this reason ([K1040]), but that check skips a workload without
`spec.replicas`. `clusterChecks` already finds the autoscaler of each
workload and its maximum (`scalerOf`, `maxOf`), so it can compare the maximum
with the zone count.

Options: a warning breaks nobody, because the autoscaler still works up to
the zone count. A refusal like [K1040] is consistent, but it needs an `error`
record, because these definitions deploy today. The warning is the better
first step.
