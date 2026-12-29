# 2026-12-29 · `cli/kix/src/cluster/readiness` · A rolling update of three or more database replicas can take longer than the 5 minutes Kix waits in total.

Kix waits at most 5 minutes for one object, also while the object makes
progress. The ClickHouse operator updates one replica at a time, and a small
server takes 80 to 90 seconds, so three replicas are close to the limit and four
are over it. The deploy then fails although the update is going well, and the
objects that depend on the installation are not applied. `--timeout` raises the
limit, but only for every object of the deploy, and the person must know in
advance. See `total_limit` in `mod.rs`.
