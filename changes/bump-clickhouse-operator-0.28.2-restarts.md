+++
kind = "note"
packages = ["experimental/clickhouse-operator"]
+++
The upgrade to `clickhouse-operator` 0.28.2 restarts the operator pod once. ClickHouse and Keeper pods keep running, unless a ClickHouseInstallationTemplate with `templating.policy: auto` in another namespace, other than the operator's, applied to their installation.
