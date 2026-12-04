+++
kind = "error"
id = "K3761"
+++
Combine multi-document YAML SOPS files into a single YAML document with one flat key-value map, then re-encrypt the file with `sops encrypt`. `kix check`, `kix plan`, `kix deploy`, and `--bundle` runs now reject YAML SOPS files that have keys outside the first document with `[K3761]`. A trailing `---`, which `sops encrypt` turns into a document holding only the `sops` block, is still accepted. `kix rollback` to a build whose SOPS file has keys outside the first document also stops with `[K3761]`: pick a newer deployment record, or fix the file and run `kix deploy`. Because `sops` decrypts only the first document, local deploys previously wrote only the first document's keys and dropped the rest without warning, while `--bundle` runs rejected the file as an unsupported format.
