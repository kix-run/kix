+++
kind = "fixed"
packages = ["experimental/clickhouse-cluster", "experimental/clickhouse-operator"]
+++
A changed `serverConfig` of `clickhouse-cluster` now restarts the servers, one replica at a time. Until now ClickHouse did not apply the settings that it reads only at the start, and nothing said so. The deploy with this change restarts each replica once, and it also applies earlier `serverConfig` changes that were still waiting.

The system tables `background_schedule_pool_log` and `backup_log` now keep 30 days, as the other log tables do. Until now they grew without end. ClickHouse renames each old table to `<name>_0` and keeps it. To free its space, drop it on every replica.
