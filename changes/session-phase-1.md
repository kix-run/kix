+++
kind = "changed"
+++
Kix now discovers a cluster's resource types in two Kubernetes API requests (`/api` and `/apis` with aggregated API discovery) instead of one request per API group version. On a small kind cluster with no changes to apply, `kix plan` and `kix deploy` now send about 25 requests instead of about 100.
