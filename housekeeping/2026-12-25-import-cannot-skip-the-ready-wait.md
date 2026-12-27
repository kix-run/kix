# 2026-12-25 · `kix/lib/surface.nix` · Cluster definitions get `kix.mkImportScope`, and no page of the docs describes it.

`surface.nix` offers `mkImportScope` to cluster definitions. One use was to
build a Service with it and pass only its `out` to `kix.mkImport`, so that a
deploy did not wait for the pods behind the Service. `kix.mkImport { waitFor =
"existence"; }` now covers that. Either describe `mkImportScope` in the docs
with a use that is left, or stop offering it to cluster definitions.
