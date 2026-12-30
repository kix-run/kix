+++
kind = "changed"
packages = ["experimental/clickhouse", "experimental/clickhouse-cluster", "experimental/clickhouse-database"]
+++
In ClickHouse 26.8.81.5, `EXPLAIN` of a query on a `SQL SECURITY DEFINER` or `NONE` view shows only `ReadFromSealedView` to a user who has just `SELECT` on the view. The view's definer still sees the whole plan. `KILL QUERY` and `max_execution_time` now also stop a query while it reads a skip index. A `POLYGON` dictionary uses a coarser grid when the configured `MAX_DEPTH` would need more than 64 times the memory of its polygons, returns the same answers, and logs the depth it used. `BACKUP` and `RESTORE` no longer reserve memory from a workload with a `MEMORY RESERVATION` resource.
