+++
kind = "changed"
packages = ["grafana", "harbor", "kube-state-metrics", "valkey", "experimental/external-dns", "experimental/immich", "experimental/immich-machine-learning", "experimental/loki", "experimental/mayastor", "experimental/n8n", "experimental/otel-collector", "experimental/plausible", "experimental/prometheus-operator", "experimental/stackgres-operator", "experimental/tailscale", "experimental/tempo", "experimental/velero"]
+++
Packages that run a workload at one replica now say why. When Kix runs such a workload at a lower availability level than the instance asks for, or refuses more than one replica under `"none"`, the warning or error now gives the package's reason.
