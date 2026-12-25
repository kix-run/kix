# 2026-12-25 · `kix/lib/eval/import.nix` · `kix.mkImport { from }` drops the outputs a package sets on `root.out`.

A package can write `root = { resource = self.service; out.port = "80"; }`.
Deployed by Kix, its instance has `out.port`. Imported with
`kix.mkImport { from = <package>; }`, it has only `name`, `fqdn`, and
`selector`, the outputs of the resource itself. `evaluateImportInstance`
unwraps `rawRoot.resource` and never reads `rawRoot.out`, which
`eval/instance.nix` calls `packageOut`.

The reference page says that such an import takes the package's `out`. Today
the user has to repeat each missing field in `mkImport { out = { ... }; }`,
and learns of it only when an app reads the field.

Reading `rawRoot.out` would fix it. Check first what happens to an output that
reads a dependency: an import has none, so that output must fail only when it
is read. Add a test with `root.out` beside those in
`kix/lib/tests/units/lib-import-namespace.nix`.
