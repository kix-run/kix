+++
kind = "fixed"
library = ["scope.mkResource"]
+++
A dependency in `requires` or `extraDeps`, such as `requires = [ database ];`, now orders the resource after the main resource of that instance. Kix used to skip the entry without a message, so `kix deploy` did not wait and `kix deploy --prune` could delete the two in the wrong order.
