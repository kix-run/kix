+++
kind = "note"
packages = ["experimental/clickhouse-operator"]
+++
The first deploy after the upgrade restarts the `clickhouse-operator` pod once, because its configuration now leaves the `kix.run/data-version` annotation out of the pods it creates. ClickHouse and ClickHouse Keeper pods do not restart.
