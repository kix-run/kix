+++
kind = "changed"
packages = ["experimental/ceph-block-pool", "experimental/ceph-cluster", "experimental/ceph-filesystem", "experimental/ceph-object-store"]
+++
Ceph 20.2.6, which `ceph-cluster` now runs with `release = "20.2"`, adjusts the number of placement groups of pools that it left alone before. If one pool sets `deviceClass` and another pool on the same disks does not, Ceph 20.2.4 did not adjust either of them. The cluster's own `.mgr` pool never sets `deviceClass`, so this applies to every cluster where a `ceph-block-pool`, `ceph-filesystem`, or `ceph-object-store` sets it. Ceph 20.2.6 can change the number soon after the upgrade, which moves data between disks in the background. You do not need to do anything. To choose the time yourself, run `ceph osd pool set noautoscale` in the Rook operator's pod before you upgrade, and `ceph osd pool unset noautoscale` when the data may move. The first command stops the adjustment for all pools.
