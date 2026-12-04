+++
kind = "changed"
cli = ["kix plan", "kix diff", "kix deploy --prune", "kix rollback --prune", "kix gc"]
+++
A custom resource that does not say whether it holds data, and declares no storage such as `spec.storage`, is now marked `(may hold data: not declared)` where Kix lists the objects it would delete, and `(holds data)` is kept for objects that do hold data. Before, both got `(holds data)`, so a prune of chart output or of objects an older Kix built marked monitoring rules and certificates like databases. The count line counts the two separately, for example `(1 holds data, 3 may hold data)`. In the JSON and YAML plan, `holds_data` on a `prune` entry means what it did before, and the new `holds_data_not_declared` field is `true` on those entries. Kix still deletes all of them without an extra step.
