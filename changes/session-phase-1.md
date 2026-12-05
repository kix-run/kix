+++
kind = "changed"
+++
Kix reads the resource types a cluster serves with far fewer requests. On Kubernetes 1.30 and later it asks for the aggregated discovery document, which takes two requests instead of one for each API group version, and on older servers it reads the group versions in parallel, at most `KIX_SWEEP_CONCURRENCY` at once. When a new CustomResourceDefinition's group version is not served yet, Kix reads only that group version again instead of every one. On a small kind cluster, `kix plan` and `kix deploy` with nothing to change now send about 25 requests instead of about 100.
