# 2026-12-23 · `kix/lib/scope/builders.nix` · A Service that the load balancer controller's own dependency puts behind it ends in "infinite recursion".

A Service whose `spec.loadBalancerClass` is the provider's
`meta.loadBalancerClass` depends on the provider's main resource. When the
provider itself reads the instance that owns the Service, the two instances need
each other. For example, `aws-load-balancer-controller` with
`metrics.enabled` reads the `prometheus` instance, and that instance has a
Service of class `service.k8s.aws/nlb`. Nix then stops with "infinite
recursion encountered" and names neither instance.

This is the same limit that any two packages have that depend on each other, and
no package in the tree does this. A Service without a class, or of another
class, is not affected.

Options:

1. Kix finds a cycle between instances before it evaluates them, and the error
   names them. This helps every such cycle, not only this one. Recommended.
2. Leave it. Turn off `metrics.enabled` on the controller, or put a proxy in
   front of the monitoring server.
