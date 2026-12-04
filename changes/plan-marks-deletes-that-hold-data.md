+++
kind = "changed"
+++
`kix plan`, `kix diff`, and the confirmation of `kix deploy --prune` mark each object that left the build and may hold data, such as a PersistentVolumeClaim or a database custom resource, with `(holds data)`, and the count line says how many there are. The JSON plan adds `holds_data` to each `prune` entry. Pruning still deletes these objects like any other.
