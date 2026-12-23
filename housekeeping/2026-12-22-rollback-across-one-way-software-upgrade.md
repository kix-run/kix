# 2026-12-22 · `kix rollback`, `scope.mkCRD` · A rollback applies an older version of software that cannot go back, and Kix does not warn.

`kix rollback` restores the image tag of the older build. Ceph has no
downgrade, and Rook v1.21.5 only logs a warning and starts the older image
(`pkg/operator/ceph/cluster/version.go`), so a rollback across a Ceph
upgrade can damage the cluster. Valkey 9.1 and ClickHouse Keeper write files
that their older versions refuse. A package can say in its header that there
is no way back, but it has no field for it, so the rollback plan shows an
ordinary image change.

Decision required from Adam: whether a package can declare such a version
line, and whether a rollback that crosses it stops or warns.
