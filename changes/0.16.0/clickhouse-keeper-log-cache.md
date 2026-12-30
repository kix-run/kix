+++
kind = "fixed"
packages = ["experimental/clickhouse-keeper"]
+++
ClickHouse Keeper no longer refuses writes because its cache of log entries fills the memory limit. The cache could grow to 1 GiB, while the default limit is 512Mi, so a busy Keeper started to refuse writes and went on doing so after a restart. The cache now holds up to 128 MiB, and Keeper reads older entries from its volume. To change the size, set `keeper_server/coordination_settings/latest_logs_cache_size_threshold` in `extraSpec.configuration.settings`. The next deploy restarts each replica once, one at a time.
