+++
kind = "fixed"
library = ["scope.mkResource", "meta.classes"]
packages = ["experimental/ingress-nginx", "experimental/envoy-gateway-controller", "experimental/traefik", "experimental/tailscale"]
+++
An Ingress, a Gateway, or a Service that names its `ingressClassName`, `gatewayClassName`, or `loadBalancerClass` as plain text now depends on the instance that serves the class. Before, only a name taken from the provider's `out` did that. Without the dependency, `kix deploy --prune` could delete the controller first when you removed both at once, which leaves the object stuck and its load balancer running. A package declares the classes it serves in `meta.classes` and `out.classNames`.
