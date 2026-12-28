# 2026-12-28 · `ceph-object-store` · A deploy that changes the version of Ceph reports success before the gateways run it.

On the kind test cluster `ceph-umbrella`, the deploy from Ceph 21.2.1 to
21.2.2 ended with `0 failed` while one of the two `rook-ceph-rgw-*` pods
still ran 21.2.1 and the new one was not ready. The deploy waits for the
CephCluster, which is the only Ceph resource it changes. Rook replaces the
gateways after the CephCluster is Ready. A user who upgrades for a security
fix in the gateway can believe that it works too early, and a gateway that
fails to start on the new version does not fail the deploy.
