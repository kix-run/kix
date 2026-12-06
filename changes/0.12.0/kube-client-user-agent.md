+++
kind = "added"
+++
Kix now sends `kix/<version>` as the `User-Agent` header on Kubernetes API requests, and the Kix operator sends `kix-operator/<version>`. Audit logs and API server client metrics now identify requests from each.
