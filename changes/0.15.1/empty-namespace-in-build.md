+++
kind = "note"
+++
`namespaces.<name>` now also works for a namespace without instances. Kix used to leave out its `Namespace`, `ResourceQuota`, `LimitRange`, and `NetworkPolicy` objects without saying so. If your cluster definition sets one of these on such a namespace, the first deploy after the upgrade creates the objects, or takes over a `Namespace` that already exists, and Kubernetes starts to enforce them. New pods that break the Pod Security level or the quota are then refused. Run `kix plan` before that deploy to see the objects.
