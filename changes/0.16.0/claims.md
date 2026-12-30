+++
kind = "error"
id = "K8890"
permanent = true
packages = ["experimental/stackgres-database", "experimental/garage-bucket", "experimental/clickhouse-database"]
library = ["scope.claim"]
+++
Two instances can no longer overwrite each other's settings on one server without an error. The build stops with `[K8890]`, names the instances, and says which option to change. This is new for two `stackgres-database` instances that take the password of one `user` from different SOPS files, or that make different users the owner of one `database`, for two `clickhouse-database` instances that name the same `user` on one server, and for two `garage-bucket` instances that may write the same `bucket` and set different `lifecycle` rules. In `stackgres-database`, `user` and `database` default to the instance name, so instances of the same name in two namespaces also count. A new `user` or `database` gives you a new user or an empty database, and the old one stays.

`mariadb-database`, `percona-mongodb-database`, and `kafka-user` refused this before with the error `Duplicate resource`, and now also show the clearer one. Your own packages can use the same check: call `scope.claim` in `build`.
