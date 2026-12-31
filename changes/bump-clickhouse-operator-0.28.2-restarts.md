+++
kind = "note"
packages = ["experimental/clickhouse-operator"]
+++
The upgrade to `clickhouse-operator` 0.28.2 restarts the operator pod once. The ClickHouse and Keeper pods that `clickhouse-cluster` and `clickhouse-keeper` create keep running.
