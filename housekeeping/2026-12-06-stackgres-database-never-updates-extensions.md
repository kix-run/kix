# 2026-12-06 · `kix/packages/experimental/stackgres-database` · A newer extension version never reaches an existing database, so the user must restart PostgreSQL and run `ALTER EXTENSION ... UPDATE` by hand.

The bootstrap Job runs `CREATE EXTENSION IF NOT EXISTS` as the `postgres`
superuser, so the superuser owns each extension. When the operator later
offers a newer version, such as `vchord` moving from 0.5.3 to 1.1.1, the
database keeps the old version. The application's own user cannot run
`ALTER EXTENSION ... UPDATE`, and Immich only logs a warning when that
fails. The change record `immich-vchord-1-1-1.md` lists the manual steps.

Kix cannot run the update right after the deploy, because the new files are
not there yet. The StackGres cluster-controller sidecar runs with
`CLUSTER_CONTROLLER_SKIP_OVERWRITE_SHARED_LIBRARIES=true` (seen on `pg-0` in
a kind test). Upstream `ExtensionReconciliator.java` then skips any
extension version whose files would overwrite a shared library, such as
`vector.so` or `vchord.so`, and marks the pod `pendingRestart`. The new
version is installed only when the pod restarts. An `ALTER EXTENSION`
before then finds the old control file and does nothing.

The team lead decided the direction on 2026-12-06, and nobody has built it
yet. A Kix deploy never restarts a database, because a deploy should not
take a database down as a side effect. The user restarts the cluster, as
they already do after a `stackgres-operator` bump, and Kix then runs the
update. Requests now carry a version range instead of an exact version
(doc 190), so the update needs no target version: `ALTER EXTENSION "<name>"
UPDATE` moves to the server's `default_version`, and the range check the
bootstrap Job already runs (`helpers.sqlCheck` on
`kix.contracts.postgresDatabase`) follows it. What stays open is the
trigger: something has to run the update after the restart, such as the
cluster's managed SQL (an `SGScript` with `retryOnError`) or the bootstrap
Job run again. Extension SQL then has two owners unless the Job's
`CREATE EXTENSION` moves into the same script.
