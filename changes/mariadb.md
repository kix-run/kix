+++
kind = "added"
packages = ["experimental/mariadb-operator", "experimental/mariadb-cluster", "experimental/mariadb-database"]
library = ["kix.contracts.experimental.mysqlDatabase"]
+++

Kix can now run MariaDB. `packages.experimental.mariadb-operator` installs the community mariadb-operator, `packages.experimental.mariadb-cluster` runs one MariaDB server or a primary with replicas, with failover, scheduled backups to an S3 bucket, point-in-time recovery, metrics, and alerts, and `packages.experimental.mariadb-database` gives one application its own database and user on it. An application reads `kix.contracts.experimental.mysqlDatabase` and states which servers and versions it supports, so the build fails when it is connected to a MariaDB and needs MySQL. A server that Kix does not run can answer the contract with `kix.mkImport`.
