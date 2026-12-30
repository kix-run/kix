+++
kind = "changed"
packages = ["valkey"]
+++
`valkey` runs the `redis_exporter` metrics sidecar v1.100.0 (was v1.93.0). The new version fixes how it counts command latency and stream lag, and exports more of `CONFIG GET`. The first deploy restarts each Valkey pod once, because the sidecar is part of the pod template.
