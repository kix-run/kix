+++
kind = "changed"
cli = ["kix build", "kix deploy", "kix graph", "kix rollback", "kix status"]
+++
`kix --help` now describes `build`, `deploy`, `graph`, and `rollback` in plain language. When the current deployment's build is unavailable, `kix rollback` warnings also explain more clearly which objects stay on the cluster and how to delete them with `kix gc`. In the `kix status` JSON schema, `"objects_from": "index"` now documents both deployment revisions and the package index written by older versions of Kix.
