+++
kind = "changed"
+++
Kix now discovers a cluster's resource types with far fewer API requests. Each discovery pass uses aggregated API discovery, which takes two requests instead of one per API group version. On a small kind cluster when nothing has changed, `kix plan` and `kix deploy` now send about 25 requests instead of about 100.
