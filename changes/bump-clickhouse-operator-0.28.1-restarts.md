+++
kind = "note"
packages = ["experimental/clickhouse-operator"]
+++
The upgrade to `clickhouse-operator` 0.28.1 restarts the operator pod once. ClickHouse and Keeper pods keep running, except in a ClickHouseInstallation that sets `hotReload` on a user's password. Upstream says that the operator restarts the ClickHouse pods of such an installation once, one after another. To go back, deploy the previous Kix version.
