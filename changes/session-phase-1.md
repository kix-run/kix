+++
kind = "changed"
+++
Kix now discovers a cluster's resource types with far fewer API requests. On Kubernetes 1.30 and later, each discovery pass uses aggregated API discovery, which takes two requests instead of one per API group version. On older Kubernetes versions, Kix fetches API group versions in parallel (up to `KIX_SWEEP_CONCURRENCY` at a time, default `8`), and when a new CustomResourceDefinition is not served yet (`404`), Kix retries only that group version instead of every group. On a small kind cluster when nothing has changed, `kix plan` and `kix deploy` now send about 25 requests instead of about 100.
