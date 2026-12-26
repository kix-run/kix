+++
kind = "error"
id = "K3398"
permanent = true
state = true
packages = ["harbor", "valkey", "experimental/ceph-cluster", "experimental/clickhouse", "experimental/clickhouse-keeper", "experimental/kafka-cluster", "experimental/mariadb-cluster", "experimental/percona-mongodb-cluster", "experimental/rabbitmq-cluster", "experimental/rocketchat"]
+++
When a deploy or a rollback would run an older version of ClickHouse (the single-server `clickhouse` package), ClickHouse Keeper, Harbor, RabbitMQ, or Valkey on data that a newer version has used, keep the newer version and fix the problem with a new deploy, or restore a backup into a new instance. `kix deploy`, `kix rollback`, and the Kix operator now stop before they apply the older version, print `[K3398]`, and name the object and both versions. Previously Kix applied it, and the software could fail to start. The new Ceph, Kafka, MariaDB, MongoDB, and Rocket.Chat packages have the same check. If the software's documentation describes a way back, follow it, then pass `--accept-migrations`. The check compares the major and minor version, except for Ceph and Harbor (the full version) and Kafka (`metadataVersion`). It needs a build made with this release on both sides, so a rollback to an earlier build does not stop.
