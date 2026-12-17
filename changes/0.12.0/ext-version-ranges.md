+++
kind = "error"
id = "K5355"
library = ["kix.contracts.postgresDatabase"]
packages = ["experimental/immich", "experimental/stackgres-database", "experimental/cnpg-database", "experimental/db-operator-database", "experimental/stackgres-cluster"]
remove-in = "0.13"
removed = true
+++
Remove `version` from entries in `extensions` on `cnpg-database`, `stackgres-database`, and `db-operator-database` instances, and from `deps.database.config.extensions` in custom packages. Extension requests no longer accept an exact `version`, and setting one stops the build with `[K5355]`. Write just the extension name to accept any version, or specify the accepted version range with `minVersion` (inclusive), `belowVersion` (exclusive), and optional `source` (custom packages can request and validate extensions in one call with `kix.contracts.postgresDatabase.helpers.requestExtensions`).

The database server now chooses which extension version is installed. To set or report that version, use the new `extensionVersions` option on `cnpg-database`, `version` in `extensions` on `stackgres-cluster`, or `{ name; version; }` in `out.extensions` on a `kix.mkImport` database. Kix checks `extensionVersions` on `cnpg-database` and `version` entries in `kix.mkImport`'s `out.extensions` against requested ranges at build time; on `stackgres-database`, the bootstrap `Job` logs each installed version during deploy and fails without retrying if any version is outside its range. `immich` now requests `vchord` at least `0.3` and below `2` instead of pinning `1.1.1`, so `immich` now works with `db-operator-database`.
