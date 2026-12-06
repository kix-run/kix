+++
kind = "silent"
cli = ["kix plan"]
+++
If you read `prune[].fate` from `kix plan --read-only -o json` or `-o yaml`, or from a saved plan file, treat `delete_not_checked` alongside `delete` as a resource that `--prune` will delete; otherwise, no changes are needed. Previously, `kix plan --prune` reported `fate: "delete"` even when the dry run stopped before checking that delete, although `delete` means the dry-run delete was accepted. It now reports `delete_not_checked` instead. Also, when Kix cannot read a removed resource's manifest from the cluster or an earlier build, orphan and delete lists now mark it `(may hold data: not read)` and JSON and YAML plans set `holds_data: true` and `holds_data_not_declared: true`, instead of listing it as holding no data.
