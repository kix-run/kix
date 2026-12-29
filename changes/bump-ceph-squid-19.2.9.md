+++
kind = "silent"
packages = ["experimental/ceph-cluster"]
touches-data = true
+++
After the first deploy with this release, a `ceph-cluster` with `release = "19.2"` runs Ceph 19.2.9 and cannot go back to an earlier version. When an S3 client copies an object inside the object gateway, Ceph 19.2.9 can store the record of the shared data in a format that 19.2.8 cannot read. Ceph also says that it does not support downgrades. Before you upgrade, run `kubectl get cephcluster -A` and check that the health is `HEALTH_OK`. Also copy the data that you cannot afford to lose to storage outside this Ceph cluster. The upgrade replaces all Ceph daemons, so pass `--timeout 30m` to `kix deploy`. After it, a deploy or a `kix rollback` that would return the cluster to an earlier version stops with `[K3398]`. If you have a problem after the upgrade, fix it with a new deploy that keeps Ceph 19.2.9. This is the last release of Ceph 19.2, and Ceph publishes no more fixes for it, including security fixes. Plan to move to `release = "20.2"` in a later deploy of its own, when the health is `HEALTH_OK` again.
