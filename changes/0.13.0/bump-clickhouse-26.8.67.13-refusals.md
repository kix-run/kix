+++
kind = "silent"
packages = ["experimental/clickhouse", "experimental/clickhouse-cluster", "experimental/clickhouse-database"]
+++
ClickHouse 26.8.67.13 refuses some queries that 26.8.65.19 accepted. `RENAME` of a table is refused when a row policy restricts the user's rows in it, or in its inner tables. `CREATE TABLE AS` from a table whose definition holds credentials is refused unless the user has `SELECT` on the source and no row policy applies to them there. A user who creates a table with `numbers`, `zeros`, `primes`, `generate_series`, or `values` in its arguments now needs the grants those arguments read. `TRUNCATE DICTIONARY` and `TRUNCATE` of a `TEMPORARY` table `ON CLUSTER` are refused before they are queued. A `bcrypt_password` that contains a zero byte is refused. A filesystem cache whose configuration sets no `path` fails with `BAD_ARGUMENTS`. Before you upgrade, check that the users who run these statements hold the grants listed here, and grant them what they lack.
