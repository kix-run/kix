+++
kind = "changed"
packages = ["experimental/clickhouse-cluster", "experimental/clickhouse-keeper"]
+++

The servers of `clickhouse-cluster` and the replicas of `clickhouse-keeper` now start as user 101 instead of root, and do not mount a Kubernetes token. The next deploy restarts each of them once, one at a time. Volumes from earlier versions stay readable, and so does going back.
