# 2026-12-24 · `cli/kix-cli/src/commands/upgrade/phases.rs` · `kix upgrade` blocks a project that uses no Kix package until it acknowledges data migrations of packages it does not have.

`packages_in_use` returns `None` when no PackageInstance names a package, because Kix 0.10.0-rc.4 and older recorded no ids. A consumer project with only packages of its own looks the same. Moving one from 0.14.1 to the 0.15 nightly stopped `kix deploy` until `kix upgrade --acknowledge harbor-2.16`, although it has no Harbor. The version the project comes from would tell the two cases apart.
