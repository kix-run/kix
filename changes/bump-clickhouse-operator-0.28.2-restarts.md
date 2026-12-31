+++
kind = "note"
packages = ["experimental/clickhouse-operator"]
+++
The upgrade to `clickhouse-operator` 0.28.2 restarts the operator pod once. ClickHouse and Keeper pods keep running, unless a ClickHouseInstallationTemplate from another namespace applied to their installation.
