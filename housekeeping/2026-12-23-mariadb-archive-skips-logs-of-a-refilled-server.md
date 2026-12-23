# 2026-12-23 · `kix/packages/experimental/mariadb-cluster` · mariadb-operator reports archived binary logs that it did not upload.

The uploader skips a log when the bucket has one with its name
(`pkg/binlog/uploader.go`), and a server that is filled again starts at 000001.
When it becomes the primary, nothing is uploaded, while `BinlogsArchived` stays
True. The alert `MariaDBArchiveIncomplete` infers this from the log numbers and
needs `metrics.enabled`. The repair is by hand: 100 times FLUSH BINARY LOGS and
a backup. `status.lastRecoverableTime` of the PointInTimeRecovery is the exact
signal, and no metric carries it.
