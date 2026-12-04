+++
kind = "error"
id = "K4586"
+++
`kix check` fails when a key listed in `keys` on `scope.mkSecret` has no value in the manifest and is missing from the Secret's SOPS file, because the deployed Secret would lack that key. It does not check a Secret of type `kubernetes.io/service-account-token`, which Kubernetes fills, or a Secret whose `ownership.cede` hands `data`, `binaryData`, or `stringData` to another manager. Kix reads the file's key names without decrypting it. Add the key to the file with `sops edit`, or correct `keys`. `kix deploy` does not check this.
