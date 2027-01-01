+++
kind = "fixed"
packages = ["experimental/openbao"]
+++
Pod 0 of an `openbao` instance with three pods no longer initializes a second, empty cluster when its volume is lost while the other pods do not answer. It asks the API server whether the claim of pod 1 exists, which shows that the cluster was initialized before, and then joins its peers. If the pod has no ServiceAccount token, it now stops before it writes to a new volume. Before, self-initialization failed on that volume and OpenBao never unsealed it again.
