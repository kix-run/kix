+++
kind = "fixed"
packages = ["experimental/clickhouse", "experimental/clickhouse-cluster", "experimental/clickhouse-database"]
+++
ClickHouse connects again to servers that speak the MySQL protocol but reject `SET sql_mode` with an expression, such as StarRocks, Doris, and Manticore, through `MySQL` tables, the `mysql` table function, and MySQL dictionaries. ClickHouse 26.8.54.12 failed these connections with `ALL_CONNECTION_TRIES_FAILED`. If you set `image.tag` to `26.8.55.16` or later, or held an instance on `26.8.51.4`, for this reason, you can remove that setting. `KILL QUERY` and `max_execution_time` now also stop a query that is still connecting to a MySQL server.
