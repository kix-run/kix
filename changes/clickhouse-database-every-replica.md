+++
kind = "fixed"
packages = ["experimental/clickhouse-database", "experimental/clickhouse-cluster"]
+++
On a new `clickhouse-cluster` with several replicas, `clickhouse-database` now waits until every replica lists all the others before it creates the database and runs the `schema` files. Until now its Job could start too early, and the deploy still succeeded. One replica then had no table, or got one in a later deploy that did not replicate, so rows written to one replica were missing on the other. The upgrade does not repair a cluster that this happened to. To check yours, run this query as the server's administrator: `SELECT database, name, count(), uniqExact(uuid) FROM clusterAllReplicas('{cluster}', system.tables) WHERE engine LIKE 'Replicated%' GROUP BY database, name`. Each table must show the number of your replicas and one UUID. The first deploy after the upgrade runs the Job of each `clickhouse-database` again.
