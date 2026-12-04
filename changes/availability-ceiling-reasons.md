+++
kind = "changed"
packages = ["grafana", "harbor", "kube-state-metrics", "valkey", "experimental/external-dns", "experimental/immich", "experimental/immich-machine-learning", "experimental/loki", "experimental/mayastor", "experimental/n8n", "experimental/otel-collector", "experimental/plausible", "experimental/prometheus-operator", "experimental/stackgres-operator", "experimental/tailscale", "experimental/tempo", "experimental/velero"]
+++
No configuration changes are needed. Availability warnings and errors for single-replica workloads in `grafana`, `harbor`, `kube-state-metrics`, `valkey`, `external-dns`, `immich`, `immich-machine-learning`, `loki`, `mayastor`, `n8n`, `otel-collector`, `plausible`, `prometheus-operator`, `stackgres-operator`, `tailscale`, `tempo`, and `velero` now explain why the workload runs only one pod. Kix includes this reason when it caps an instance or workload at `"none"` availability, or when it rejects configuring more than one replica on that workload.
