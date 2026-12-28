+++
kind = "fixed"
packages = ["experimental/ceph-cluster"]
+++
With `release = "21.2"`, the exporter and crash collector pods of `ceph-cluster` no longer run out of memory. Until now they restarted again and again, so Ceph's per-daemon metrics and its crash reports were missing. Storage was not affected. Both pods can now use up to 512Mi, and the exporter requests 288Mi on each node that runs Ceph daemons. The next deploy replaces these pods once. The other release series do not change.
