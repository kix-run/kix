+++
kind = "security"
packages = ["experimental/ceph-cluster"]
cve = ["GHSA-hx7p-2crw-hxhc"]
workaround = "set `images.\"21.2\".tag` to `v21.2.2` and `images.\"21.2\".digest` to `sha256:f2b9ba5d37f385a605906d879ff33f680efcd7293f32739305e589a5a3cfdefb` on the `ceph-cluster` instance."
+++
`ceph-cluster` with `release = "21.2"` now runs Ceph 21.2.2 (was 21.2.1), which fixes GHSA-hx7p-2crw-hxhc in the object gateway. A user who could write through a Swift TempURL could read another user's objects by adding an `X-Copy-From` header. The gateway now refuses every TempURL request that has this header. S3 requests do not change. The first deploy after the upgrade replaces all Ceph daemons of a 21.2 cluster, so pass `--timeout 30m`. The gateways are replaced last, and the deploy can report success before they run 21.2.2. The fix works once they do. The versions for `release = "19.2"` and `release = "20.2"` do not change in this record.
