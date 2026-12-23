# 2026-12-22 · `kix/packages/experimental/envoy-gateway` · A LoadBalancer Service that an operator creates does not depend on the load balancer provider.

Envoy Gateway creates its proxy Service from the EnvoyProxy object, so Kix
never sees the Service and adds no edge from the Gateway to the
`aws-load-balancer-controller` instance. A `kix deploy --prune` that removes
both can delete the controller first. The Service then keeps its finalizer,
and the load balancer stays in AWS. The how-to guide tells users to remove
them in two deploys. A Service that Kix renders gets the edge from its
`loadBalancerClass` (`loadBalancerClassProvider` in
`kix/lib/scope/validators.nix`). The same gap
exists for every custom resource whose operator creates such a Service, for
example a CloudNativePG Cluster with `managed.services`.
