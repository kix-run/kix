+++
kind = "changed"
library = ["kix.operandPolicy"]
+++
Existing clusters and packages need no changes. When a network policy's `kix.run/operand-of` annotation names a resource in the build, such as a database operator's `Cluster`, `kix deploy` now applies the policy before that resource. When pruning, Kix deletes that resource and waits until it is gone before deleting the policy. Previously, pruning could delete the policy while the operator's pods were still shutting down and cut off their network access. `kix.operandPolicy` and `kix.expose` already set `kix.run/operand-of`, and Kix now also sets it on egress policies generated for namespaced custom resources with `factBehavior.endpoint = "terminate"`. The first deploy after upgrading reapplies those egress policies once to write the annotation.
