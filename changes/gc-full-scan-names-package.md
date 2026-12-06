+++
kind = "added"
state = true
+++
`kix gc --full-scan` now shows which package instance an orphaned resource came from. When `kix deploy` or `kix rollback` keeps a removed package resource on the cluster (for example, when run without `--prune`), Kix records its former package instance in `spec.objects[].instance` on the kept-orphans `PackageInstanceRevision`. Orphans carried over from an earlier kept-orphans revision have no `spec.objects[].instance` entry, so `kix gc --full-scan` shows no package for them unless they are `PackageInstance` resources or still carry the retired `kix.run/package` annotation.
