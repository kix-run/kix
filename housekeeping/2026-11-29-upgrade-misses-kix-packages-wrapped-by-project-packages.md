# 2026-11-29 · `cli/kix-cli/src/commands/upgrade/phases.rs` · `kix upgrade` does not count a Kix package that a project's own package wraps.

`kix upgrade` reads the packages in use from `spec.package` of each PackageInstance in its builds (`phases::packages_in_use`). A project's own package that wraps a Kix package, by calling it with changed arguments, gets an instance with no package id. A record that names only the wrapped package, such as a stored-data change, then does not count for that project. `kix upgrade` leaves it out of `dataChanges`, so `kix deploy` does not ask for `--acknowledge` before the data moves.

One option: have the library record, on the wrapper's PackageInstance, the ids of the Kix packages it builds from, and read those as packages in use too.
