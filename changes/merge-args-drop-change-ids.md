+++
kind = "changed"
packages = ["experimental/arc", "experimental/descheduler", "experimental/infisical-operator", "experimental/prometheus-operator", "experimental/snapshot-controller", "experimental/spegel", "experimental/tempo"]
+++
When `extraArgs` sets a flag that the package reserves, the error no longer starts with `[K8006]`, `[K4740]`, or `[K9425]`. Those change ids marked the Kix 0.10 release, when these packages started to refuse more spellings of their reserved flags. The packages still refuse the same flags.
