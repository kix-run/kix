# 2026-12-28 · `kix/packages/experimental/clickhouse-cluster` · The `ch-health` Job does not run again when an upgrade or a spec change replaces the servers.

`ch-health` checks the servers once, after the first deploy. Its definition does not change with the servers' version or settings, so Kix leaves the finished Job alone. Seen on kind with `clusters/test-clickhouse-operator-upgrade.nix`: a change of `resources.requests.cpu` replaced both ClickHouse pods, and the Job kept its first result. It was seen before in the upgrade of `clusters/test-clickhouse.nix` from 26.8.67.13 to 26.8.72.6.
