+++
kind = "changed"
packages = ["experimental/clickhouse-operator", "experimental/clickhouse-cluster", "experimental/clickhouse-keeper"]
+++
After you change a `clickhouse-cluster` or `clickhouse-keeper` instance, `kix deploy` now waits until the operator has applied the change to every replica. Before, the deploy could finish while the pods still ran the old configuration or version. The operator now reports which version of the spec it has applied (`status.observedGeneration`), and Kix reads it. Deploys that restart ClickHouse or Keeper pods can take longer. By default, the wait ends after 3 minutes without progress, or after 5 minutes in total. For a longer rollout, raise both limits with `kix deploy --timeout`, such as `--timeout 15m`. The new wait starts once operator 0.28.1 has reconciled the installation, so a deploy that upgrades the operator and changes an installation together can still finish early.
