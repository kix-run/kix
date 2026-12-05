# 2026-12-05 · `cli/kix-cli/src/commands/deploy/mod.rs` · The stateful replacement stop gives a command that names the wrong cluster.

`migration_gate` builds its "Next" command from `graph().cluster_name`. A cluster file whose flake key differs from its `name` gets a command that fails. A deploy of the flake key `zz-replace-kind`, whose cluster is named `replace`, printed `kix deploy replace --accept-migrations`, and `replace` is not a cluster of the project.
