# 2026-12-06 · `cli/kix/src/cluster/readiness/imports.rs` · An import marker for a cluster-scoped kind records its target with the marker's namespace.

The kind flavor's `platform-storage` marker imports `StorageClass/standard`.
Its revision entry (`spec.imports[].target`) says `namespace: kube-system`,
although StorageClasses have no namespace and the marker carries no
`kix.run/import-namespace`. `import_target_from_manifest` seems to fall back
to the marker's own namespace. The deploy on kind still passed, so readiness
resolves the scope elsewhere, but any reader that trusts `target.namespace`
gets the wrong id. See `cli/kix/tests/fixtures/cluster-state/0.12.0/revisions.json`.
