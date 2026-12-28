# 2026-12-28 · `run-ceph-storage-with-rook.mdx` · The guide does not say that Kix stops a Ceph downgrade.

The section "Upgrade" tells the reader not to use `kix rollback` after a Ceph
upgrade, because Rook would start the older version. Since the CephCluster
carries a `dataVersion`, Kix stops such a deploy or rollback with `[K3398]`.
A reader who meets that error finds no mention of it in the guide.
