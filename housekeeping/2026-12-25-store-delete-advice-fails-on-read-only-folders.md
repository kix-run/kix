# 2026-12-25 · `cli/kix-core/src/eval/helm.rs` · The advice to run `rm -rf` on Kix's local store fails.

`stuck_message` tells the user to delete the store with `rm -rf`. Nix makes
the folders in a store read-only, so `rm` stops with "Permission denied".
The message also calls this safe, but the store holds the deployed builds
that Kix keeps, and nobody has checked what a rollback does without them.
