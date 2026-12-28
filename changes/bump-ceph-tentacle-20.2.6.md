+++
kind = "security"
packages = ["experimental/ceph-cluster"]
cve = ["GHSA-hx7p-2crw-hxhc"]
workaround = "set `images.\"20.2\".tag` to `v20.2.6` and `images.\"20.2\".digest` to `sha256:63c595a2a5f2734e809a4581fe797e0415e1c868888bc78fcd4c80ac2cc1909b` on the `ceph-cluster` instance."
+++
`ceph-cluster` with `release = "20.2"` now runs Ceph 20.2.6 (was 20.2.4), which fixes GHSA-hx7p-2crw-hxhc in the object gateway. A user who could write through a Swift TempURL could read another user's objects by adding an `X-Copy-From` header. The gateway now refuses every TempURL request that has this header. Ceph 20.2.5, which this update includes, also makes the daemons check the tickets that clients log in with more strictly. The first deploy after the upgrade replaces all Ceph daemons of a 20.2 cluster, so pass `--timeout 30m`. Ceph does not support going back to 20.2.4, and Kix stops a deploy or a rollback that would. The versions for `release = "19.2"` and `release = "21.2"` do not change in this record.
