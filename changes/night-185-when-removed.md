+++
kind = "added"
library = ["scope.mkResource", "scope.mkClusterResource", "scope.mkCR"]
cli = ["kix plan --read-only -o json", "kix deploy --plan FILE --dry-run -o json", "kix deploy", "kix gc"]
state = true
+++
No action is needed. `scope.mkResource`, `scope.mkClusterResource`, and `scope.mkCR` now accept `whenRemoved = "keep"` to leave an object on the cluster after it is removed from the build. `kix deploy --prune`, the Kix operator, and `kix gc` leave kept objects in place until you delete them with `kubectl`. Text plans and `kix gc` list them under `Kept on the cluster`, and JSON plan output (`kix plan --read-only -o json` and `kix deploy --plan FILE --dry-run -o json`) gives their `prune` entries the new fate `kept_declared`. Kix updates the `packageinstancerevisions.kix.run` CustomResourceDefinition (schema revision `3`) and records `spec.objects[].whenRemoved: keep` on the object's `PackageInstanceRevision`. Earlier versions of Kix ignore that field and may prune the object.
