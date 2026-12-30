+++
kind = "silent"
packages = ["experimental/ceph-cluster"]
+++
After the first deploy with this release, a `ceph-cluster` with `release = "21.2"` runs Ceph 21.2.2 and cannot go back to 21.2.1. Ceph does not support a downgrade to an earlier point release. Before you upgrade, run `kubectl get cephcluster -A` and check that the health is `HEALTH_OK`. Also back up the data that you cannot afford to lose. After the upgrade, a deploy or a `kix rollback` that would return the cluster to 21.2.1 stops with `[K3398]`. If you have a problem after the upgrade, fix it with a new deploy that keeps Ceph 21.2.2. The format of the stored data does not change.
