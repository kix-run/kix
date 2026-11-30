+++
kind = "changed"
+++
When a registry refuses access during `kix pin set`, the error now notes that Kix did not save the pin and suggests running the command again with `--digest sha256:<digest>` to save a known digest without contacting the registry. The `--help` text and reference docs for `--digest` and `--no-resolve` also explain why the two flags cannot be combined: `--digest` already skips the registry, while `--no-resolve` saves no digest.
