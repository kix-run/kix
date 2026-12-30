+++
kind = "security"
packages = ["experimental/mariadb-cluster"]
+++
`mariadb-cluster` runs mysqld-exporter v0.21.0, which is built with Go 1.27.3 (was 1.26.1). The newer Go contains security fixes for its HTTP and TLS code, which the exporter uses to serve the metrics and to connect to MariaDB.
