+++
kind = "silent"
cli = ["kix plan"]
+++
If you read `plan.prune.items[].fate` from a saved plan file, or `prune.items[].fate` from `kix plan --read-only -o json` or `-o yaml`, treat `delete_not_checked` the same as `delete` when checking what `--prune` will delete. Otherwise, no changes are needed. Previously, `kix plan --prune` set `fate` to `delete` even when the dry run stopped before checking that delete. It now uses `delete` only when the dry-run delete is accepted and `delete_not_checked` when the dry run stops earlier. When Kix cannot read a removed resource's manifest from the cluster or an earlier build, it no longer treats that resource as holding no data. Lists of removed and deleted resources now mark it `(may hold data: not read)`, and saved, JSON, and YAML plans set `holds_data: true` and `holds_data_not_declared: true` on its `prune.items[]` entry.
