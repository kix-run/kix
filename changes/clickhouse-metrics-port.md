+++
kind = "fixed"
packages = ["experimental/clickhouse-cluster", "experimental/clickhouse-keeper"]
+++
Prometheus and VictoriaMetrics find the metrics of `clickhouse-cluster` and `clickhouse-keeper`. Both packages asked for the metrics port by number, but their pods did not declare that port, so no pod was scraped. `ClickHouseDown` and `ClickHouseKeeperDown` fired after 10 minutes, and the other alerts of the two packages could not fire. Each Keeper pod, and each ClickHouse pod that serves metrics, restarts once on the first deploy with this version.
