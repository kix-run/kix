+++
kind = "changed"
packages = ["experimental/clickhouse", "experimental/clickhouse-cluster", "experimental/clickhouse-database"]
+++
ClickHouse 26.8.51.4 refuses some things that 26.8.40.7 allowed. `CREATE HANDLER`, `ALTER HANDLER`, `DROP HANDLER`, and `SHOW HANDLERS` now belong to a new `HANDLER ADMIN` privilege group, so a user who manages HTTP handlers through a `CREATE`, `ALTER`, or `DROP` grant needs `HANDLER ADMIN` as well. A user can no longer log in when a user with the same name exists in another user directory, for example an LDAP user and a user created with `CREATE USER`, and `CREATE USER` now refuses such a name. A `Kafka` table no longer reads properties that name files on the server, such as `kafka.ssl_ca_location`, from a named collection created with `CREATE NAMED COLLECTION`. Such a table stops consuming until you move the collection into `serverConfig` or use the `.pem` properties, such as `kafka.ssl_ca_pem`.
