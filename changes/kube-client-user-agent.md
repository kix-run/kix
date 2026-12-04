+++
kind = "added"
+++
Kix now sends `kix/<version>` as the User-Agent on its requests to the Kubernetes API server, and the Kix operator sends `kix-operator/<version>`, so audit logs and per-client metrics can show which requests came from Kix and which from the operator.
