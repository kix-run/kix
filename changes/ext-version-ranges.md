+++
kind = "error"
id = "K5355"
library = ["kix.contracts.postgresDatabase"]
packages = ["experimental/immich", "experimental/stackgres-database", "experimental/cnpg-database", "experimental/db-operator-database", "experimental/stackgres-cluster"]
+++
A request for a PostgreSQL extension (`deps.database.config.extensions`, or the `extensions` option of `stackgres-database`, `cnpg-database`, or `db-operator-database`) no longer takes an exact `version`, and setting one fails the build with `[K5355]`. Give the range of versions the application accepts instead, with `minVersion` (inclusive), `belowVersion` (exclusive), and `source`; package authors can request and check extensions in one call with `kix.contracts.postgresDatabase.helpers.requestExtensions`. The database server now decides the installed version. To set it, use the new `extensionVersions` option on `cnpg-database`, `version` in the `stackgres-cluster` instance's `extensions`, or `{ name; version; }` in a `kix.mkImport`'s `out.extensions`; Kix then checks the version against the range when it builds. On StackGres, the bootstrap Job logs each installed version and fails the deploy when one is outside its range. `immich` now accepts any `vchord` version from 0.3 up to, but not including, 2, and works with `db-operator-database`.
