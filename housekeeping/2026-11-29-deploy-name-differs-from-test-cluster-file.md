# 2026-11-29 · `clusters/test-spegel.nix` · `kix deploy test-spegel` refuses, because the cluster is registered as `spegel`.

The bump instructions name a test cluster by its file, `clusters/test-<name>.nix`, but `kix deploy` takes the name the file gives to `buildCluster`. The refusal says "not defined" and "Nothing was built or changed", and suggests `kix list clusters`. Its header says `kix build spegel` but does not say that the deploy key differs from the file name. Put the deploy key in the cluster header, or have the refusal name the file's key.
