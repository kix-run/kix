+++
kind = "added"
library = ["scope.mkCRD", "scope.mkCRDRef", "scope.mkCR"]
cli = ["kix deploy"]
+++
An `anyCondition` entry in a custom resource's `readiness.failed` takes an optional `hint`, a sentence that says what to do next. `kix deploy` prints it at the end of the failure message in place of the advice to change the resource. A `path` entry with `rejected = true` now prints its `hint` too. Before, Kix ignored it there.
