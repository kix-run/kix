+++
kind = "security"
packages = ["experimental/clickhouse-operator"]
cve = ["CVE-2026-97044", "CVE-2026-97047", "CVE-2026-97048", "CVE-2026-97049", "CVE-2026-97050", "CVE-2026-97053"]
+++
`clickhouse-operator` now deploys Altinity clickhouse-operator 0.28.1, up from 0.28.0. Upstream builds the operator and its metrics exporter with Go 1.27.5, up from 1.27.4, and `golang.org/x/net` 0.64.0, up from 0.62.0, which fix CVE-2026-97044, CVE-2026-97047, CVE-2026-97048, CVE-2026-97049, CVE-2026-97050, and CVE-2026-97053. The operator's ClusterRole also loses its permissions on PersistentVolumes, which the operator does not use.
