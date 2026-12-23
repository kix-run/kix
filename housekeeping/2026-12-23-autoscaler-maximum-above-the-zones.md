# 2026-12-23 · `kix/lib/eval/availability.nix` · An autoscaler whose maximum exceeds the zones builds without a word, and once it scales past them every deploy fails.

At availability `zone`, a Deployment that leaves `spec.replicas` to an
autoscaler gets a limit of one pod per zone. With three zones and
`maxReplicas = 4`, the fourth pod can never be scheduled. A fixed count of 4
is refused for this reason ([K1040]), but that check skips a workload without
`spec.replicas`. `clusterChecks` already finds the autoscaler of each
workload and its maximum (`scalerOf`, `maxOf`), so it can compare the maximum
with the zone count.

Seen on a live cluster with three zones. Under load the fourth pod stayed
Pending, and `kix status` exited with 2. After that, every `kix deploy` waited
180 seconds for the Deployment and stopped, although the deploy did not change
the Deployment. The deploy that lowered `maxReplicas` to 3 stopped too, because
the HorizontalPodAutoscaler waits for the Deployment it scales. So did the
deploy that removed the load. `kubectl patch hpa` was the way out.

There are two problems. The build accepts a maximum that cannot fit, and a
deploy cannot repair an unready object when the repair is in an object that
depends on it.

Decision required from Adam: whether the build refuses such a maximum or warns.

- Refuse it, as [K1040] does for a fixed count. This is recommended, because
  the result is a cluster that no deploy can repair. It needs an `error`
  record: these definitions deploy today, and work until the load is high.
- Warn. This breaks nobody, and a user who misses the warning can still get
  stuck.
