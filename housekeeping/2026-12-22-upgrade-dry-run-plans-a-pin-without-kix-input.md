# 2026-12-22 · `cli/kix-cli/src/commands/upgrade/choose.rs` · `kix upgrade --dry-run` says it would pin the Kix library in a project whose `flake.nix` has no input named `kix`.

The dry run exits 0 and prints "Next: run `kix upgrade --to <version>`". That command then stops with "flake.nix has no input named kix". `project_version` turns every lock error except an unreadable lock or a bad setting into "pins no version", so the dry run never reports the missing input.
