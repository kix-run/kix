+++
kind = "changed"
+++
`kix plan`, `kix deploy`, `kix rollback`, and `kix diff` now group unused import markers separately after other removed objects, making removed resources easier to spot. Earlier versions of Kix created `PackageInstance` objects (such as `crd-ref-*`, `secret-ref-*`, and `service-ref-*`) for imported resources, which Kix no longer creates. Old marker objects stay on the cluster until `kix gc` or `--prune` deletes them. `kix plan` and runs that delete orphans (`--prune` or `--operator`) list each marker, while `kix deploy`, `kix rollback`, `kix plan --read-only`, and `kix diff` show a one-line summary unless you pass `-v`. In `-o json`, `-o yaml`, and saved plan files, each marker's `prune` entry sets `import_marker: true`.
