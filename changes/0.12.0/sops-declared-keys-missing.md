+++
kind = "error"
id = "K4586"
permanent = true
+++
If `kix check` fails with `[K4586]`, add the missing keys to the Secret's SOPS file with `sops edit`, or update `keys` on `scope.mkSecret` (or the package option that sets it) to match the file. `kix check` now reads key names from YAML and JSON SOPS files without decrypting them. It fails when a declared key has no value in `stringData` or `data` and is missing from the SOPS file, because `kix deploy` would leave that key out of the Secret. This check skips `kubernetes.io/service-account-token` Secrets (which Kubernetes populates) and Secrets that cede `data`, `binaryData`, or `stringData` (or keys within them) in `ownership.cede`. `kix deploy` does not run this check.
