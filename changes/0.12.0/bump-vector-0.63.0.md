+++
kind = "security"
packages = ["experimental/clickhouse-logs", "experimental/loki-logs"]
+++
`clickhouse-logs` and `loki-logs` now run Vector 0.63.0 (was 0.62.0). Vector's `kubernetes_logs` source now trusts only the cluster's CA when it connects to the Kubernetes API, and no longer also trusts the system's CA store (upstream pull request 27363, no CVE). Inside a cluster the agent reads the service account's CA, so the package needs no change. The first deploy restarts each agent pod once, and each agent continues from the read positions the old one saved. If you add a `remap` transform on metric events through `settings`, read Vector's 0.63 upgrade guide: VRL now shows a metric's value under a field named for its type, such as `.gauge`, so `encode_json(.)`, `keys(.)` and `exists(.gauge)` return different results. To go back, deploy the previous Kix version.
