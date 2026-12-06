+++
kind = "added"
library = ["kix.operandPolicy"]
+++
`kix.run/operand-of` can now name a resource in another namespace using `<group>/<Kind>/<namespace>/<name>`, while `<group>/<Kind>/<name>` still names a resource in the same namespace. Use the four-part form on a `Service`, `PodDisruptionBudget`, `NetworkPolicy`, or `CiliumNetworkPolicy` that selects pods created at runtime for a resource in another namespace. In `kix.operandPolicy`, `operandOf` accepts `<group>/<Kind>/<namespace>/<name>` as a string, or writes that four-part annotation automatically when you pass a resource from another namespace.
