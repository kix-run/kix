+++
kind = "fixed"
packages = ["experimental/clickhouse", "experimental/clickhouse-cluster", "experimental/clickhouse-database"]
+++
ClickHouse 26.8.81.5 fixes wrong results of 26.8.72.6. `SELECT ... FINAL` on a `Backup` database returned old row versions for `Replicated*MergeTree` tables that use the default Keeper path. Distributed queries with `enable_analyzer = 0` and three or more conditions in `HAVING` gave wrong results. A column was missing when `additional_result_filter` was only the name of that column. A dictionary with the layout `POLYGON` could find no polygon for a point that lies inside one, when the map had very many small polygons over a wide range, such as a row of 1000 squares. If you stored values from such lookups, compute them again.

These now work and failed before: reading a subcolumn of a `Nested` member added with `ADD COLUMN` (which could also crash the server), changing a `JSON` column with `UPDATE` when its paths change their type, and inserts after `DETACH` and `ATTACH` of a materialized view with a `UNION`. `DROP TABLE IF EMPTY` no longer deletes a temporary table that has rows. After a failed start, an `S3Queue` table no longer forgets which files it has processed.

Servers and tables that failed to load now start: `S3` tables that combine `headers(...)` with a named argument, some `S3` tables from before 26.6 with `PARTITION BY`, and `Kafka` tables whose named collection holds a setting that ClickHouse refuses. Such a `Kafka` table still reads and writes nothing until you correct the collection. The release also fixes several server crashes, among them one in the functions `polygonsUnion*`, `polygonsIntersection*`, and `polygonsSymDifference*`, whose results can change for some invalid polygons.
