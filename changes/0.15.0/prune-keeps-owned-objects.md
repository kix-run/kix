+++
kind = "fixed"
cli = ["kix deploy", "kix gc", "kix rollback"]
+++
`kix deploy --prune`, `kix rollback --prune`, `kix gc`, and the Kix operator no longer take down a custom resource whose controller refuses its deletion. When a controller holds a deletion with a finalizer, for example because Ceph volumes still use a `CephFilesystem`, Kubernetes used to delete the pods and Secrets that the resource owns at once, and the application lost its storage. They now stay until the controller agrees.
