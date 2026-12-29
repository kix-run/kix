+++
kind = "error"
id = "K1631"
library = ["scope.mkResource", "kix.healthCheck"]
permanent = true
+++
Kix refuses an entry in `requires`, `extraDeps`, `root.requires`, or `root.postHooks` that is not a resource, a dependency, or null, such as a string. The same holds for `crRequires` and `installedBy` of `scope.mkCRD` and `scope.mkCRDRef`. Before, Kix ignored such an entry in most of these lists, so nothing waited for it. List the resource itself, such as `self.migration`. `root.requires` and `root.postHooks` now also take a dependency, and skip null, so a package can list a part that it sometimes leaves out.
