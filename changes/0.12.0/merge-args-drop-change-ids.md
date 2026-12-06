+++
kind = "changed"
packages = ["experimental/arc", "experimental/descheduler", "experimental/infisical-operator", "experimental/prometheus-operator", "experimental/snapshot-controller", "experimental/spegel", "experimental/tempo"]
+++
No configuration changes are needed. When `extraArgs` sets a reserved flag on `arc`, `descheduler`, `infisical-operator`, `prometheus-operator`, `snapshot-controller`, `spegel`, or `tempo`, the build error no longer starts with `[K8006]`, `[K4740]`, or `[K9425]`. All seven packages still reject the same flags. Those IDs pointed to the Kix 0.10 changelog entries.
