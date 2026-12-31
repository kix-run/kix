+++
kind = "security"
packages = ["experimental/clickhouse-operator"]
+++
`clickhouse-operator` now deploys Altinity clickhouse-operator 0.28.2, up from 0.28.1. A ClickHouseInstallationTemplate can no longer change ClickHouseInstallations in other namespaces, unless it is in the operator's own namespace. The operator's ClusterRole also loses permissions it does not use, such as deleting ClickHouseInstallations and ClickHouseKeeperInstallations.
