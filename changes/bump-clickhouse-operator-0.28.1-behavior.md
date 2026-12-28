+++
kind = "changed"
packages = ["experimental/clickhouse-operator"]
+++
`clickhouse-operator` 0.28.1 handles two failures differently. When a ClickHouseInstallation refers to a ClickHouseKeeperInstallation that the operator cannot find or reach, the operator now stops the reconcile with the status `Aborted`, keeps the last working Keeper settings, and tries again by itself. Before, it could write an empty Keeper configuration. An installation built by `clickhouse-cluster` lists its Keeper servers directly, so this does not affect it. The metrics exporter now exits, and Kubernetes restarts it, when it cannot open its port. Its queries also stop on the server after 30 seconds. `operatorConfig` accepts two new settings, `pod.localhostHostAlias` and `pod.localhostHostAliasIPv6`. Changing either one restarts all ClickHouse and Keeper pods.
