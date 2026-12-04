+++
kind = "changed"
+++
`kix plan`, `kix diff`, and `kix deploy --prune` now label removed objects that may hold data, such as PersistentVolumeClaims and database custom resources, with `(holds data)` and count them in the section header. JSON plan output sets `holds_data: true` on matching `prune` entries. `--prune` still deletes these objects like any other removed resource.
