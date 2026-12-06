+++
kind = "changed"
library = ["kix.operandPolicy"]
+++
`kix deploy` now orders a network policy whose `kix.run/operand-of` annotation names an object in the same deploy before that object. It applies the policy before the object, such as a database operator's `Cluster`, and a prune deletes the object and waits until it is gone before it deletes the policy. Before, a prune could delete the policy while the operator's pods were still shutting down, which cut off their network access. `kix.operandPolicy` and `kix.expose` already write the annotation, so packages need no change. The egress policy Kix builds for the pods of a custom resource whose kind sets `factBehavior.endpoint = "terminate"` now carries the annotation too, so the first deploy after upgrading applies those policies once more.
