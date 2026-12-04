+++
kind = "changed"
cli = ["kix build", "kix deploy", "kix graph", "kix rollback", "kix status"]
+++
`kix --help` now describes `build`, `deploy`, `graph`, and `rollback` without internal terms such as `activation` or `DAG`. Warnings from `kix rollback` when the current deployment's build is unavailable also state more clearly which objects remain on the cluster and how to clean them up with `kix gc`. The JSON schema of `kix status` now describes the `index` source as the deploy record's revisions, or the package index that an older Kix stored on the record.
