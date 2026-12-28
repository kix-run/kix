+++
kind = "fixed"
cli = ["kix plan", "kix diff"]
+++
`kix plan --read-only` no longer reports a change to an import (`kix.mkImport`, `scope.mkSecretRef`, `scope.mkServiceRef`, or `scope.mkCRDRef`) that is already deployed. This happened on clusters first deployed with Kix 0.9 or older, which wrote a `PackageInstance` object for each import. Later versions of Kix no longer update those objects, but the plan still compared the build with them. Once such an import changed, the plan showed the same change again after every deploy. The plan now compares the build with what the last deploy recorded. It still lists the old objects as unused import markers, and `kix gc` or `kix deploy --prune` deletes them.
