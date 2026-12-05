+++
kind = "changed"
packages = ["experimental/loki", "experimental/n8n"]
+++
No configuration changes are needed. When a cluster sets `k8sVersion` below 1.25, Kix now emits a warning and continues the build instead of failing with `[K0459]` (`loki`) or `[K1269]` (`n8n`). Loki's Helm install page and n8n's Helm chart specify Kubernetes 1.25 or later, but Kubernetes 1.24 serves every API both packages use.
