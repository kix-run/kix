+++
kind = "error"
id = "K9375"
library = ["scope.mkResource", "scope.mkClusterResource"]
permanent = true
+++
Remove `kix.run/derived-by` from `annotations` and `extra.metadata.annotations` on any resource built with a `scope` builder. If a network policy selects pods created at runtime by an operator or controller, set `kix.run/operand-of` (or build the policy with `kix.operandPolicy` and `operandOf`) instead. `scope` builders now stop the build with `[K9375]` when a resource sets `kix.run/derived-by`. Kix reserves that annotation for resources it generates automatically so a package cannot mark its own network policy as Kix-generated to bypass validation check 12 (`validation.networkPolicySelectsPods`).
