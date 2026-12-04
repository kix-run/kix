+++
kind = "changed"
+++
`kix --help` now describes `build`, `deploy`, `graph`, and `rollback` without internal terms such as `activation` or `DAG`. Warnings from `kix rollback` when the current deployment's build is unavailable also state more clearly which objects remain on the cluster and how to clean them up with `kix gc`.
