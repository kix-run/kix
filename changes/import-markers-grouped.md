+++
kind = "changed"
+++
`kix plan`, `kix deploy`, `kix rollback`, and `kix diff` now count the import markers left by an earlier version of Kix on a single line after the other objects that left the build, with what happens to them: without `--prune` they stay until `kix gc` deletes them. Use `-v` to list each one. In `-o json` output, each of these markers has `import_marker: true` in its `prune` entry. Previously, a cluster first deployed by an earlier version listed every `crd-ref-*`, `secret-ref-*`, and `service-ref-*` marker as a separate kept object, which hid the real objects that left the build.
