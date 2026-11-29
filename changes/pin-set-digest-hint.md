+++
kind = "changed"
+++
When a registry refuses a digest lookup during `kix pin set`, the error message now suggests re-running the command with `--digest sha256:<digest>` to record the digest without querying the registry. The `--help` text and documentation for `--digest` and `--no-resolve` also clarify why the two flags conflict: `--digest` already skips the registry, while `--no-resolve` saves no digest.
