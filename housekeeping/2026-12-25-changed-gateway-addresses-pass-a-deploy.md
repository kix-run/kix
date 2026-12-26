# 2026-12-25 · `kix/packages/experimental/envoy-gateway` · A changed `addresses` on a running ClusterIP Gateway passes the deploy and has no effect.

The deploy succeeds, but the Service of the proxies keeps its old address,
because Kubernetes does not let a ClusterIP change. Envoy Gateway then fails
every later update of those proxies, so other changes to the Gateway do not
arrive either.

Deleting the Service was enough on a kind cluster: Envoy Gateway created it again
with the new address. On another cluster the controller's leader pod had to be
deleted too.
