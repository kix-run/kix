# 2026-12-17 · `kix/packages/experimental/stackgres-operator` · The bundled PgBouncer stays at 1.26.1, which PgBouncer 1.26.2 fixes.

`versions.properties` pins `pgbouncer=1.26.1-build-6.60`. PgBouncer 1.26.2 (2026-12-15) fixes ten security issues in 1.26.x, including CVE-2026-145682 and CVE-2026-145686. Check whether StackGres ships a build on 1.26.2 and bump the pin, or record that it does not. See `pgbouncer/pgbouncer` release notes for `pgbouncer_1_26_2`.
