+++
kind = "added"
library = ["scope.mkResource", "scope.mkClusterResource", "scope.mkCR"]
cli = ["kix plan --read-only -o json", "kix deploy --plan FILE --dry-run -o json", "kix deploy", "kix gc"]
state = true
+++
No action is needed. `scope.mkResource`, `scope.mkClusterResource`, and `scope.mkCR` now accept `whenRemoved = "keep"` to leave an object on the cluster after it is removed from the build. `kix deploy --prune`, the Kix operator, and `kix gc` leave kept objects in place until you delete them with `kubectl`. Text plans and `kix gc` list them under `Kept on the cluster`, and JSON plan output (`kix plan --read-only -o json` and `kix deploy --plan FILE --dry-run -o json`) gives their `prune` entries the new fate `kept_declared`. Kix records the choice as `spec.objects[].whenRemoved: keep` on the object's `PackageInstanceRevision`, in revision format `3`. Older versions of Kix cannot read format `3` revisions and stop with an error asking you to upgrade, as the upgrade note on format `3` revisions describes.
