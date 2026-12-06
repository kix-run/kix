# 2026-12-06 · `kix/packages/experimental/stackgres-database` · A new pinned extension version never reaches an existing database, so the user must run `ALTER EXTENSION ... UPDATE` by hand.

The bootstrap Job of `stackgres-database` runs `CREATE EXTENSION IF NOT
EXISTS` as the `postgres` superuser, so the superuser owns each extension.
When a consumer moves a pinned version, such as `immich` moving `vchord`
from 0.5.3 to 1.1.1, StackGres installs the new files, but the database
keeps the old extension version. The application's own database user cannot
run `ALTER EXTENSION ... UPDATE`, because it does not own the extension, and
Immich only logs a warning when that fails. The `changes/immich-vchord-1-1-1.md`
record lists the manual steps. The bootstrap Job could run
`ALTER EXTENSION "<name>" UPDATE TO '<version>'` for each pinned extension
and put the versions in its script, so a new pin reruns it. That only works
if PostgreSQL has restarted onto the new library first, for an extension in
`shared_preload_libraries` such as `vchord`. Nobody has tested that order,
because no StackGres build offers vchord 0.5.3 to upgrade from.
