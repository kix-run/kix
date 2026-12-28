# 2026-12-28 · `ceph-cluster` · The exporter and crash collector pods are OOM-killed with `release = "21.2"`.

On the kind test cluster `ceph-umbrella` (arm64), every
`rook-ceph-exporter-*` and `rook-ceph-crashcollector-*` pod is killed for
lack of memory and restarts in a loop. It happens with Ceph 21.2.1 and with
21.2.2. The storage works, but the exporters' metrics and the crash
reports are missing. `kix deploy` reports success.

`kix/packages/experimental/ceph-cluster/default.nix` sets the memory limits
of Rook's Helm chart v1.21.5: 128Mi for the exporter and 60Mi for the crash
collector. In copies of the two pods with a limit of 600Mi, on 21.2.2, the
peak was 139 MiB for the exporter and 160 MiB for the crash collector.
Raise both limits, after measuring them with `release = "19.2"` and
`"20.2"`, on amd64, and on a node with more disks. The exporter reads every
daemon on its node, so it may need more there.
