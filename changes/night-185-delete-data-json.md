+++
kind = "added"
cli = ["kix plan -o json", "kix deploy --log-format json"]
+++
No changes to existing scripts are needed. In `kix plan -o json` and `-o yaml`, each `prune` entry now includes `data` (`{ answer, why, outcome }`), reporting whether the resource holds data (`"yes"`, `"no"`, or `"not_known"`), why, and when known whether deleting it deletes or keeps that data (`outcome.fate` is `"deleted"` or `"kept"`). `packages.summary.deleted_with_data` counts pruned resources with `answer: "yes"` unless `outcome.fate` is `"kept"`. In `kix deploy --log-format json`, the `prune_start` event adds `deletes_data` (omitted when empty) listing entries in `resources` that hold or may hold data unless Kix knows their data stays on the cluster.
