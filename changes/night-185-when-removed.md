+++
kind = "added"
library = ["scope.mkResource", "scope.mkCR"]
cli = ["kix plan --read-only -o json", "kix deploy --dry-run -o json", "kix deploy", "kix gc"]
state = true
+++
No changes are needed. `scope.mkResource` and `scope.mkCR` take `whenRemoved = "keep"`, which leaves an object on the cluster after it leaves the build. No `kix deploy --prune`, Kix operator prune, or `kix gc` deletes it. Text plans list it under `Kept on the cluster`, and the `prune` entries of the JSON plan (`kix plan --read-only -o json`, `kix deploy --plan FILE --dry-run -o json`) give it the new fate `kept_declared`. Kix records the choice as `spec.objects[].whenRemoved: keep` on the object's PackageInstanceRevision, and raises that CustomResourceDefinition's number to 3, so an earlier Kix that deploys the cluster ignores the field and may prune the object.
