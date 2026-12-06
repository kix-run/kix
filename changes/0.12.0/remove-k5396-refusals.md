+++
kind = "changed"
library = ["kix.guardArgs"]
+++
Clusters and packages that already build on Kix 0.10 or later need no changes. If you are upgrading a custom package from Kix 0.9 or earlier, replace `kix.guardArgs` with `kix.mergeArgs { inherit scope; parser = "..."; args = [ ... ]; } config.extraArgs`. `kix.mergeArgs` takes the package's own flags in `args` and returns the full argument list (or flag attribute set), so assign its result directly instead of combining it with `++` or `//`. Kix removed the `[K5396]` migration error from Kix 0.10, so `kix.guardArgs` now fails with `attribute 'guardArgs' missing`.
