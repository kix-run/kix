+++
kind = "fixed"
packages = ["experimental/clickhouse-operator"]
+++
`clickhouse-operator` 0.28.1 fixes several bugs. The operator no longer reconciles a finished ClickHouseKeeperInstallation again and again, and it can list the objects of a ClickHouseKeeperInstallation again. An update of a Service that the API server refuses no longer deletes the Service. When the first replica of a shard loses its volume, the operator removes the old replica's metadata through another replica of the shard, so its tables can be created again. A replica whose tables the operator could not copy is no longer marked as finished. A server setting read from a Secret no longer restarts ClickHouse when the Secret has not changed.
