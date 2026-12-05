+++
kind = "security"
packages = ["experimental/stackgres-operator"]
cve = ["CVE-2026-102268", "CVE-2026-144304"]
+++
`experimental/stackgres-operator` moves from StackGres 1.19.6 to 1.19.7. The operator and cluster-controller images now ship only patronictl 4.1.5, which removes the PyJWT and certifi versions affected by CVE-2026-102268 and CVE-2026-144304. The release also rebuilds every operand image (build 6.60) on updated base images, with Fluent Bit 5.2.1, WAL-G 3.0.11, kubectl 1.36.7 and 1.37.3, and the OpenTelemetry Collector 0.166.0. It ships the same PostgreSQL minors as 1.19.6. The operator Pod restarts once. Each existing `SGCluster` reports `PendingRestart` until you restart it, for example with an `SGDbOps` of type `restart` or `securityUpgrade`, which moves its Pods to the new image builds and keeps its PostgreSQL minor. Going back to 1.19.6 works.
