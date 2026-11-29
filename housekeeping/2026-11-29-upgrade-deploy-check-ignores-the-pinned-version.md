# 2026-11-29 · `cli/kix-cli/src/commands/upgrade/acknowledge.rs` · `check_deploy` blocks deploys on data changes from releases the project has not reached yet.

While `kix upgrade` is stopped part of the way, `dataChanges` in `kix-upgrade.json` lists every stored-data change from the starting version up to the target. `check_deploy` does not know which version the project is pinned to. So a run that stops before its first pin, or at an intermediate step, blocks `kix deploy` on changes that ship in later releases. A deploy at that pin does not run those releases, so the person must acknowledge a data migration that has not happened yet.

One option: record each change's release (it is already in `dataChanges`) and the version the project is pinned to, and have `check_deploy` count only the changes up to that version.
