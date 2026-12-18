# 2026-12-18 · `kix/packages/experimental/tailscale` · A ProxyGroup's two replicas get no spread and no budget, so they can share a node.

The operator runs a ProxyGroup's pods in its own namespace, and placement
reaches them only through a ProxyClass. `out.mkProxyGroup` gets neither the
caller's availability level nor the cluster topology, and the operator makes
no PodDisruptionBudget for a ProxyGroup. Fixing it needs a choice of builder
API: `mkProxyGroup` takes the caller's `availability` and renders its own
ProxyClass and budget, or the package spreads every ProxyClass per parent
resource, which needs a level option and `matchLabelKeys` that name the set.
