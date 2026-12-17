# 2026-12-17 · `cli/kix/src/cluster/topology.rs` · The replica-fit warning says a future Kix will limit replicas on spread that Kix never changes.

For a `DoNotSchedule` spread without `minDomains`, `ReplicaOverflow::describe`
says the extra replicas "will stay Pending when a future version of Kix
enforces that limit". The library now sets `minDomains` on every spread it
derives, so a constraint without it was written by a package author or a
chart, and Kix will not change it. The how-to
`set-the-cluster-availability-level.mdx` no longer repeats the promise.
