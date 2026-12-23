# 2026-12-23 · `cli/kix-cli/src/commands/status/text.rs` · The "Next: run `kix deploy <cluster>`" line prints the cluster's name, and `kix deploy` takes the flake key.

The two differ when a project gives several definitions the same cluster name,
for example one per step of a migration. Running the printed command then
fails with "cluster is not defined in this project". Status knows the key when
the user typed it.
