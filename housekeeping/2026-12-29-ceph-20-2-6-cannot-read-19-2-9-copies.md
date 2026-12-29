# 2026-12-29 · `ceph-cluster` · Ceph 20.2.6 cannot read what 19.2.9 writes when an S3 client copies an object.

Ceph 19.2.9 and 21.2.1 write version 3 of the refcount record on the shared
data of a copied object (`src/cls/refcount/cls_refcount_ops.h` upstream).
20.2.6 reads only version 2. The change is in the 20.2 branch
(https://github.com/ceph/ceph/pull/72824, milestone v20.2.7), after 20.2.6.
A cluster that moves from 19.2.9 to 20.2.6 can still read its objects, but
copying such an object again returns the status 500, and garbage collection
cannot free the space of deleted copies. The build cannot refuse the move,
because it does not know which version the cluster runs. When the package
moves `release = "20.2"` to 20.2.7, remove the paragraph about 20.2.6 from the
section "Upgrade" of `run-ceph-storage-with-rook.mdx`.
