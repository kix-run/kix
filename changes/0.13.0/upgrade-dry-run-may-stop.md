+++
kind = "fixed"
+++
`kix upgrade --dry-run` no longer says `kix upgrade` will stop for every config change in the version range, or that every behavior and data change requires review. Because `--dry-run` does not build clusters, it cannot tell yet which changes apply to your clusters. It now says that config changes stop `kix upgrade`, and behavior or data changes need review, only if your clusters are affected. `kix upgrade` and `kix upgrade --dry-run` also now list changes that affect only `kix` commands or flags under `Command changes (check scripts and CI)` instead of with config changes, because command changes never fail a cluster build.
