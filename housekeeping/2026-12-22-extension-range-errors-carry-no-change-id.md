# 2026-12-22 · `kix/contracts/stable/postgresDatabase.nix` · A package cannot attach a change ID to the version range of an extension it requests.

`requestExtensions` takes `name`, `minVersion`, `belowVersion`, and `source`,
and builds the errors itself, so its records have no `id`. When a package
raises a bound, the new refusal must print the ID of its change record. The
`immich` package puts `[K5908]` at the start of `source`, so the ID appears in
the middle of the message and not at its start.
