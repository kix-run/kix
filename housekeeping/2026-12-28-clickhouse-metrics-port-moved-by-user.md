# 2026-12-28 · `kix/packages/experimental/clickhouse-cluster`, `clickhouse` · A metrics port moved in `serverConfig` is not followed.

With `serverConfig.prometheus.prometheus.port = 9464`, ClickHouse serves its
metrics on 9464, while the package's container port and monitor stay at 9363. With
`port = null` ClickHouse serves none, and the port and the monitor stay too. In
both cases the scrape fails and `ClickHouseDown` fires on a healthy server.
`metricsEndpointOn` looks only for a removed section. The repair is to read the
port from the merged configuration and use it for the port, the monitor, and the
condition, or to refuse another port.
