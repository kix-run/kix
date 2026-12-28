# clickhouse-database bootstrap can miss a replica of a new clickhouse-cluster

On a fresh deploy of `clusters/test-clickhouse.nix` (kind, ClickHouse 26.8.58.3),
the `ha-events` bootstrap Job ran `CREATE DATABASE ... ON CLUSTER '{cluster}'`
while the operator still listed only `chi-ch-default-0-0` in the cluster
definition. The Job's output named one host, and `events` existed on replica
0 only. Replica 1 had no `events` database after the deploy completed, so
rows inserted on replica 0 were not replicated.

The Job waits for the Service, not for every replica named in the
installation to appear in `system.clusters`. Options: make the Job wait until
`system.clusters` lists the replica count the `clickhouse` contract
publishes, or have the clickhouse-cluster package publish readiness only
after the operator reports every host in the cluster definition. A later
deploy that reruns the Job repairs it.

The later deploy then created `events` on replica 1 as a separate `Atomic`
database, so its `events.events` got its own UUID and Keeper path
(`/clickhouse/tables/{uuid}/{shard}`). The two replicas then held separate
tables that did not replicate to each other. Rerunning the Job does not
repair that part.

- Hit again 2026-12-22 while upgrading ClickHouse from 26.8.67.13 to 26.8.72.6.
  The first deploy left replica 1 without `events.events`. The next deploy
  created it there with its own UUID.
- Hit again 2026-12-28 while upgrading clickhouse-operator from 0.28.0 to 0.28.1. The first deploy, at 0.28.0, left replica 1 without the `events` database.
