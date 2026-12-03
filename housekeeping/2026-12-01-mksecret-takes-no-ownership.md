# 2026-12-01 · `kix/lib/scope/builders.nix` · `scope.mkSecret` takes no `ownership`, so a package cannot cede a Secret's `data`.

A field report (Kix 0.10.0) needed a chart-style Secret that ships empty and that a controller fills in. `mkSecret` (builders.nix, `mkSecret =`) accepts no `ownership` argument, though `scope.mkResource` and `scope.mkCRD` do. Before adding the argument, check whether `keys` alone already works: Kix then sends no `data`, so the controller should own it. If it does not, the cause is more likely the drift or secret checks than the missing argument.
