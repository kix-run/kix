+++
kind = "error"
id = "K1631"
library = ["scope.mkResource", "kix.healthCheck"]
permanent = true
+++
Kix refuses an entry in `requires`, `extraDeps`, `root.requires`, or `root.postHooks` that is not a resource, a dependency, or null, such as a string. Kix ignored such an entry in `requires` and `extraDeps`, so the resource did not wait for anything. List the resource itself, such as `self.migration`. `root.requires` and `root.postHooks` now skip null, so a package can list a part that it sometimes leaves out.
