+++
kind = "changed"
+++
Kix now discovers a cluster's resource types with far fewer Kubernetes API requests. Instead of querying each API group version separately, Kix reads `/api` and `/apis` using aggregated API discovery (two requests per check). On a small kind cluster with no changes, `kix plan` and `kix deploy` now send about 25 requests instead of about 100.
