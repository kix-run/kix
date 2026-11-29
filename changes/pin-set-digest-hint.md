+++
kind = "changed"
+++
When the registry refuses `kix pin set`'s request for a digest, the error now also suggests running the same command with `--digest sha256:<digest>`, which records the digest without querying the registry. The help for `--digest` and `--no-resolve` now explains why the two cannot be combined: `--digest` already skips the registry, and `--no-resolve` records no digest.
