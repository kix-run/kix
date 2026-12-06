# 2026-12-06 · `kix/packages/experimental/stackgres-database` · A new pinned extension version never reaches an existing database, so the user must restart PostgreSQL and run `ALTER EXTENSION ... UPDATE` by hand.

The bootstrap Job runs `CREATE EXTENSION IF NOT EXISTS` as the `postgres`
superuser, so the superuser owns each extension. When a consumer moves a
pinned version, such as `immich` moving `vchord` from 0.5.3 to 1.1.1, the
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

Decision required from Adam: whether a Kix deploy may restart a database.
1. Keep the manual steps. No new code. Every pin change costs the user a
   restart and an `ALTER EXTENSION` per database.
2. Let the user restart, and let Kix run the `ALTER EXTENSION` afterwards.
   For example, the cluster's managed SQL (an `SGScript` with
   `retryOnError`) fails until `pg_available_extensions.default_version`
   equals the pin, then runs `ALTER EXTENSION "<name>" UPDATE TO '<pin>'`.
   The restart stays manual, as it already is after a `stackgres-operator`
   bump. Extension SQL then has two owners unless the Job's
   `CREATE EXTENSION` moves into the same script.
3. Have Kix also restart the cluster when a pinned version with a shared
   library changes, with an `SGDbOps` of type `restart` named after the
   versions. That needs no manual step, but a deploy then restarts or fails
   over the database, which Kix does nowhere else.
Recommendation: option 2. It removes the step that needs a superuser login
and keeps restarts under the user's control. Nobody can test it today
without an operator bump: StackGres 1.19.7 offers only one version of each
extension (see `2026-12-06-stackgres-offers-only-newest-extension-version.md`).
