+++
kind = "error"
packages = ["experimental/loki"]
id = "K1417"
permanent = true
+++
On `loki` instances, remove `ingester.wal.dir`, `storage_config.tsdb_shipper.active_index_directory`, `compactor.working_directory`, `common.storage.congestion_control`, and `common.storage.object_store` from `settings`, and remove `-ingester.wal-dir`, `-tsdb.shipper.active-index-directory`, `-compactor.working-directory`, `-common.storage.congestion-control.*`, `-common.storage.object-store.*`, `-store.retention`, `-compactor.retention-enabled`, and `-schema-config-file` from `extraArgs`. Configure retention with `retention.period`, `retention.streams`, and `settings.compactor.retention_enabled`, object storage with `deps.s3Bucket` and `bucketFrom`, and extra schema periods in `settings.schema_config.configs`. Kix now stops the build when `settings` or `extraArgs` sets any of these keys or flags, because custom directory paths could place data on `/tmp` (which a pod restart wipes) and the storage, retention, and schema overrides replaced the package's configured storage and checked settings at startup.
