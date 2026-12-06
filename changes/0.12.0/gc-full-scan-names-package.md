+++
kind = "added"
state = true
+++
`kix gc --full-scan` now shows which package instance an orphaned resource belonged to. When `kix deploy` or `kix rollback` keeps a removed package resource on the cluster (such as when run without `--prune`), Kix records its former package instance in `spec.objects[].instance` on the kept-orphans `PackageInstanceRevision`. Resources orphaned by earlier versions of Kix, or listed in a kept-orphans revision rebuilt by `kix gc --full-scan`, have no `spec.objects[].instance` entry. For those resources, `kix gc --full-scan` shows a package only if they are `PackageInstance` objects or still have the retired `kix.run/package` annotation.
