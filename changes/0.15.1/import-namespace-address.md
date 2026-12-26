+++
kind = "note"
library = ["kix.mkImport"]
+++
`kix.mkImport` with both `from` and `namespace` now takes its address and its network policy from `namespace`, where the imported object is. Kix used the namespace of the import instance instead, so `out.fqdn` named a Service that is not there, and the generated policy allowed traffic to the wrong pods. If a cluster definition uses both arguments, the first deploy after the upgrade changes the network policy of each app that uses the import: it may then reach the pods in `namespace`, and no longer the pods with the same labels in the namespace of the import instance. With default deny in `namespace`, Kix also writes a policy there that lets the app in. Run `kix plan` before that deploy to see the changed policies. You can remove a hand-written `out.fqdn` or policy that worked around this. Imports without `from` or without `namespace` do not change.
