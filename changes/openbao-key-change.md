+++
kind = "added"
packages = ["experimental/openbao"]
+++
The unseal key of an `openbao` instance can change. Name the old key as `deps.previousUnsealKey` and `seal.previousKeyId`, give the new one a new `seal.keyId`, and deploy. The next deploy can remove the old key. OpenBao needs a recovery key for this, which it does not make itself. The reconcile Job now checks for one, and the package's notes say how to make it.
