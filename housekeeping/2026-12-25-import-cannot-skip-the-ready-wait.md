# 2026-12-25 · `kix/lib/eval/import.nix`, `cli/kix/src/cluster/readiness/imports.rs` · A deploy waits for every imported Service, and no setting turns that off.

A project imports a broker with `kix.mkImport { from = ...; namespace = ...; }`
only so that Kix writes the network policy of the one app that calls it. The
broker is down. The next deploy waits for a ready endpoint of the broker and
ends as failed, although the project's other apps do not need it.

For a database the wait is right, so it should stay the default. An import
without `kind` or `from` does not wait, but then Kix knows no pods and writes
no policy. One way around this works on kind: build the Service with
`kix.mkImportScope { ... }` and `scope.mkResource`, and pass only its `out` to
`kix.mkImport { out = service.out; }`. The address keeps the fact that the
policy comes from. `kix/lib/surface.nix` offers `mkImportScope` to cluster
definitions, but no page of the docs describes it. A setting on `kix.mkImport` for "write the policy, do not wait"
would solve it. Decide first whether the deploy should still report that the
object is missing.
