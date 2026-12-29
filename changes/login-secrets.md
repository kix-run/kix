+++
kind = "added"
library = ["kix.loginSecrets"]
packages = ["experimental/clickhouse-database", "experimental/cnpg-database", "experimental/stackgres-database"]
+++
`kix.loginSecrets` creates the two Secrets of a login: one that the application reads, and one with the password beside the server. The database packages and `kafka-user` use it. When you write the password's Secret yourself and it has no `username` key, `clickhouse-database`, `cnpg-database`, and `stackgres-database` now also name the second Secret that you must create.
