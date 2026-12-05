+++
kind = "added"
+++
`kix plan` now accepts `-o json`, `-o yaml`, and `--detail` (`plain`, `fields`, or `manifests`) without `--read-only`. Scripts can read server-side dry-run and `--offline` plans as JSON or YAML, using the same schema as `kix plan --read-only` and `kix diff`.
