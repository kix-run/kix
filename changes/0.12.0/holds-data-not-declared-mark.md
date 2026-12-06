+++
kind = "changed"
cli = ["kix plan", "kix diff", "kix deploy --prune", "kix rollback --prune", "kix gc"]
+++
No configuration changes are needed, and pruning and `kix gc` still delete removed resources without an extra prompt. In orphan and delete lists (`kix plan`, `kix diff`, `kix deploy`, `kix rollback`, and `kix gc`), a custom resource without a `kix.run/holds-data` annotation or a storage field such as `spec.storage` is now marked `(may hold data: not declared)`, while `(holds data)` is reserved for resources known to hold data. Previously, both showed `(holds data)`, so Helm chart resources and objects deployed by an older version of Kix flagged monitoring rules and certificates alongside databases. Section headers count the two separately, such as `(1 holds data, 3 may hold data)`. In JSON and YAML plans, `prune` entries keep `holds_data: true` for both cases and add `holds_data_not_declared: true` for those undeclared custom resources.
