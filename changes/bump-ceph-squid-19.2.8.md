+++
kind = "security"
packages = ["experimental/ceph-cluster"]
cve = ["GHSA-hx7p-2crw-hxhc"]
workaround = "set `images.\"19.2\".tag` to `v19.2.8` and `images.\"19.2\".digest` to `sha256:7ee84bfe74b0c3b13645338c71c21e08d4e1dd487e60200ddc9bfe230d2d765b` on the `ceph-cluster` instance."
+++
`ceph-cluster` with `release = "19.2"` now runs Ceph 19.2.9 (was 19.2.7). Since 19.2.8, Ceph fixes GHSA-hx7p-2crw-hxhc in the object gateway. A user who could write through a Swift TempURL could read another user's objects by adding an `X-Copy-From` header. The gateway now refuses every TempURL request that has this header. S3 requests do not change. The first deploy after the upgrade replaces all Ceph daemons of a 19.2 cluster, so pass `--timeout 30m`. Ceph does not support going back to 19.2.7, and Kix stops a deploy or a rollback that would. The versions for `release = "20.2"` and `release = "21.2"` do not change in this record.
