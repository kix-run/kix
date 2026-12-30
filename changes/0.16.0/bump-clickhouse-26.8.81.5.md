+++
kind = "security"
packages = ["experimental/clickhouse", "experimental/clickhouse-cluster", "experimental/clickhouse-keeper", "experimental/clickhouse-database"]
cve = ["CVE-2026-144713", "CVE-2026-144714"]
+++
ClickHouse 26.8.81.5 fixes security issues in 26.8.72.6. The CVEs are in the `krb5` library. A server reaches the code of CVE-2026-144714 when it accepts a Kerberos ticket, and no ClickHouse code calls the code of CVE-2026-144713. Upstream names no CVE for the other fixes. The first deploy after you upgrade restarts every ClickHouse and Keeper pod once.

A user could learn values from a column they may not read through an `ALIAS` column, `ALTER ... UPDATE`, `ALTER ... DELETE`, `ALTER ... MODIFY SAMPLE BY`, or a `TTL`, and from the borders that `EXPLAIN PIPELINE` printed. A user who may read only a view could learn values it hides when its query calls a table function with credentials, and `EXPLAIN` showed the table, columns, and indexes behind some `SQL SECURITY DEFINER` and `NONE` views. A user who may only insert into the source of a `SQL SECURITY DEFINER` or `NONE` materialized view could read other tables through `additional_result_filter`.

A partition value in a query with `ON CLUSTER`, or in a `Replicated` database, could read a table the user has no grant for. A user could read temporary tables of other sessions through an `Overlay`, `Remote`, or `Cluster` database, a materialized view, or `mergeTreeAnalyzeIndexesUUID`. The query of an ODBC dictionary could run several statements on SQL Server. The `SETTINGS` of a dictionary that reads from the local server could exceed the limits of the dictionary's user.

A `Backup` database could open a different backup after a restart than the one its creator was allowed to read, and `RESTORE` read part files from an S3 bucket that the backup's metadata names without checking the user's grants. A user could replace a schema file that other users read with `format_schema`. A failed query with `FORMAT AvroConfluent` could send uninitialized memory of the server to the client. An endpoint in the `protocols` section whose `type` or `impl` changed kept serving the old protocol, with its old handlers, until the server restarted.

A row policy that uses `toTime`, created with `use_legacy_to_time = 1` or `compatibility` 26.6 or older, could show the rows it hides. After `ALTER USER ... RENAME TO`, open sessions kept the old user name.
