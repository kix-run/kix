+++
kind = "changed"
packages = ["experimental/loki-logs", "experimental/clickhouse-logs"]
+++
No configuration changes are needed. The `loki-logs` and `clickhouse-logs` agent pods now tolerate all taints, including `NoExecute` taints such as `CriticalAddonsOnly`, so they ship pod logs from those nodes too. The first deploy after you upgrade restarts existing agent pods once. The `loki-logs` metrics Service now carries an `app.kubernetes.io/name` label, and its ServiceMonitor matches that label too.
