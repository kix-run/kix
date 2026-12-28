+++
kind = "note"
packages = ["experimental/clickhouse-operator"]
+++
The upgrade to `clickhouse-operator` 0.28.1 restarts the operator pod once. ClickHouse and Keeper pods keep running, except in a ClickHouseInstallation that sets `hotReload` on a user's password. Upstream says that such an installation gets a one-time rolling restart. To go back, deploy the previous Kix version. That restarts the ClickHouse pods of a `hotReload` installation once more.
