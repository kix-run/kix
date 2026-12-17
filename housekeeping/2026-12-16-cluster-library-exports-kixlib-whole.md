# 2026-12-16 · `kix/lib/default.nix`, `kix/lib/mkFlake.nix` · Cluster definitions get the whole package vocabulary as `kix.kixlib`.

`own` in `kix/lib/default.nix` lists `kixlib`, and `surface.nix` offers it to clusters. That hands a cluster definition every package helper through one name that `surface.nix` cannot check helper by helper. The readers found are in `mkFlake.nix`: it calls `kix.kixlib.pins`, although `pins` is already a cluster helper, and it passes `kix.kixlib` to `peekPackageMeta`. Neither reader needs the whole set exported.
