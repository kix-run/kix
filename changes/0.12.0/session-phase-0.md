+++
kind = "added"
+++
Kix and the Kix operator now read the `KIX_API_COMPRESSION` environment variable. Set `KIX_API_COMPRESSION=0` to stop requesting gzip-compressed responses from the Kubernetes API server, including when the operator connects with its service account instead of a kubeconfig.
