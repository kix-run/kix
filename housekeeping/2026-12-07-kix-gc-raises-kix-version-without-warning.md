# 2026-12-07 · `cli/kix-cli/src/commands/gc/` · `kix gc` can lock older Kix out of a cluster without a warning.

A `kix gc` that deletes anything names the running Kix as the writer on the deploy lock (`cli/kix/src/cluster/head/lock.rs`, `release`). When that Kix is a newer minor than the last writer, older minor versions can no longer deploy, roll back, or gc the cluster afterwards. `kix plan`, `kix deploy`, and `kix rollback` warn about this through `kix::cluster::stops::raises`; `kix gc` does not call it.
