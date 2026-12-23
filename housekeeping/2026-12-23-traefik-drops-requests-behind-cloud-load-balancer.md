# 2026-12-23 · `kix/packages/experimental/traefik` · Traefik drops requests during an update behind a cloud load balancer unless the user changes its shutdown settings.

A cloud load balancer keeps sending connections to a pod for a while after
Kubernetes stops it. By default Traefik accepts none after `SIGTERM`. On an
EKS cluster with a Network Load Balancer, 752 of 2,513 requests failed when
Traefik restarted. None failed with a readiness gate, cross-zone load
balancing, and Traefik accepting connections for longer. The user must know to
set `transport.lifeCycle.requestAcceptGraceTimeout` in `extraArgs` and to raise
`terminationGracePeriodSeconds`. The guide `create-aws-load-balancers` shows
how, but nothing in the build says so.

Decision required from Adam: whether the package sets the accept period itself
when its Service names a `loadBalancerClass`, which makes each pod take longer
to stop, or leaves it to the user.
