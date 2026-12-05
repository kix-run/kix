+++
kind = "changed"
packages = ["experimental/loki", "experimental/n8n"]
+++
`loki` and `n8n` no longer refuse a cluster that declares a Kubernetes version older than 1.25 (`[K0459]` and `[K1269]`). They now warn instead, because upstream's support statement is the only reason for the minimum, and neither package uses an API that Kubernetes 1.24 does not serve.
