# 2026-12-28 · `ceph-cluster` · The exporter and crash collector pods are OOM-killed with `release = "21.2"`.

On the kind test cluster `ceph-umbrella`, every `rook-ceph-exporter-*` and
`rook-ceph-crashcollector-*` pod is killed for lack of memory and restarts
in a loop. It happens with Ceph 21.2.1 and with 21.2.2, on arm64 and on
amd64. The storage works, but the exporters' metrics and the crash reports
are missing. `kix deploy` reports success.

`kix/packages/experimental/ceph-cluster/default.nix` sets the memory limits
of Rook's Helm chart v1.21.5: 128Mi for the exporter and 60Mi for the crash
collector. Copies of the two pods on `node-a` with a limit of 600Mi, on
21.2.2, reached these peaks (`memory.peak` of the cgroup):

| | arm64 | amd64 |
|---|---|---|
| exporter | 141 MiB | 268 MiB |
| crash collector | 160 MiB | 289 MiB |

A limit chosen from the arm64 numbers would still kill both pods on amd64.
Raise both limits above the amd64 peaks, after measuring `release = "19.2"`
and `"20.2"`, and a node with more disks. The exporter reads every daemon on
its node, so it may need more there.
