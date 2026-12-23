# 2026-12-23 · `kix plan` · A renamed instance is shown as one added and one removed package.

Renaming a `ceph-cluster` instance writes the same 33 objects again, because their
names do not depend on the instance. The plan still says
`+ storage 20.2.4 (35 resources)` and `- ceph 20.2.4 (35 resources)`. A reader takes
the second line for the deletion of the Ceph cluster. Only the object list below it is
right: two objects left the build.
