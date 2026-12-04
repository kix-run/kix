+++
kind = "error"
id = "K4586"
+++
Add any missing keys to your Secret's SOPS file with `sops edit`, or update `keys` on `scope.mkSecret` to match the file. `kix check` now reads key names from YAML and JSON SOPS files without decrypting them and fails with `[K4586]` when a declared key has no inline value in the manifest and is missing from the SOPS file, because the deployed Secret would lack that key. This check skips `kubernetes.io/service-account-token` Secrets (which Kubernetes populates) and Secrets whose `ownership.cede` delegates `data`, `binaryData`, or `stringData` to another manager. `kix deploy` does not run this check.
