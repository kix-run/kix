+++
kind = "changed"
packages = ["experimental/clickhouse-operator", "experimental/clickhouse-cluster", "experimental/clickhouse-keeper"]
+++
After you change a `clickhouse-cluster` or `clickhouse-keeper` instance, `kix deploy` now waits until the operator has applied the change to every replica. Before, the deploy could finish while the pods still ran the old configuration or version. The operator now reports which version of the spec it has applied (`status.observedGeneration`), and Kix reads it. Deploys that restart ClickHouse or Keeper pods can take longer. If a rollout takes longer than the default limit of 3 minutes, raise it with `kix deploy --timeout`, such as `--timeout 15m`.
