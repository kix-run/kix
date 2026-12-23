# 2026-12-23 · `kix/packages/experimental/mariadb-cluster` · A MariaDB restore ends at the first change of primary after the backup.

The operator replays the logs of one server only (`pkg/binlog/binlog.go`), and
every rolling update changes the primary. Without `restore.targetTime`, a restore
that stops early still ends Ready. After a switch, a backup by hand closes the
gap, and the alert `MariaDBBackupBehindPrimaryChange` asks for it. Until someone
takes that backup, up to a day of writes can be in the bucket and out of reach.
