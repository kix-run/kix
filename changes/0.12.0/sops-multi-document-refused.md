+++
kind = "error"
id = "K3761"
permanent = true
+++
If a YAML SOPS file has keys in more than one YAML document, put all keys into one flat map in a single document and re-encrypt the file with `sops encrypt`. `kix check`, `kix plan`, `kix deploy` (including `--bundle`), and `kix rollback` now stop with `[K3761]` when a YAML SOPS file has keys outside its first document. A trailing `---` is still accepted, because `sops encrypt` writes only the `sops` metadata block after it. If `kix rollback` hits `[K3761]` on an older build, try another deployment record, or fix the file and run `kix deploy`. Because `sops` decrypts only the first document, local deploys previously dropped keys from later documents without warning, while `--bundle` runs rejected the file as an unsupported format.
