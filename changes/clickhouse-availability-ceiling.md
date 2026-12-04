+++
kind = "changed"
packages = ["experimental/clickhouse"]
+++
No configuration changes are needed. `clickhouse` (`packages.experimental.clickhouse`) now caps its availability level at `"none"` because it runs a single server with embedded Keeper and stores one copy of the data. When a cluster or instance requests a higher availability level, Kix runs the instance at `"none"` and emits a warning with that reason. Set `availability = "none"` on the instance to silence the warning, or use `clickhouse-cluster` (`packages.experimental.clickhouse-cluster`) for replicated ClickHouse.
