# 2026-12-06 · `kix/packages/experimental/immich` · A pinned extension version on StackGres stops working as soon as the extension repository publishes a newer version.

The StackGres 1.19.7 operator offered only the newest version of each
extension it was asked for, on a new PostgreSQL 16 cluster in a kind test.
It refused `vector` 0.8.6 ("available 0.8.7"), `timescaledb` 2.30.2
("available 2.31.2") and `vchord` 0.5.3 ("available 1.1.1"), although
`extensions.stackgres.io/postgres/repository/v2/index.json` still lists
those versions for PostgreSQL 16. The operator then fails to reconcile the
whole `SGCluster`, so every database on it stops, not only the one that
asked for the extension. That is how `immich`'s `vchord` 0.5.3 pin broke
homelab-kind with no change in Kix. `immich` is the only package that pins
a version (`requiredExtensions` in `default.nix`), so its pin breaks again
at the next VectorChord release. Immich itself checks the VectorChord range
it supports (`>=0.3 <2`) at startup and stops with a clear message when the
installed version is outside it. Asking for `vchord` without a version would
break only when a release leaves that range. It would also let `immich` run
on `db-operator-database`, which refuses pinned versions. Nobody has checked
which rule in the operator picks the newest version, or whether an existing
cluster pinned to an older version keeps reconciling.
