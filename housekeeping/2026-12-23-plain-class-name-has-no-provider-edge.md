# 2026-12-23 · `kix/lib/scope/builders.nix` · An Ingress or a Gateway that writes its class name as plain text does not depend on the controller that serves the class.

A `kix deploy --prune` that removes both can delete the controller first. When
the controller puts a finalizer on the object, as the AWS Load Balancer
Controller and the Tailscale operator do, the object cannot be deleted and its
load balancer keeps running. A name read from the controller's `out` carries
the dependency, and so does everything `kix.expose` builds. A Service is
covered by `meta.loadBalancerClass`.

An edge from the builder does not work. The names of an IngressClass and a
GatewayClass depend on the controller's options, so the builder would have to
read the controller's `out`. A controller can depend on the instance that owns
the Ingress, for example on a monitoring server with a web interface, and the
evaluation then recurses without an end.

Options:

1. A cluster check over the finished objects that warns about a plain name a
   Kix instance serves. Cheap, but a package that takes the class name as an
   option gives the user no way to fix it.
2. The CLI adds the edge when it orders deletions: it sees the finished
   objects and the IngressClass and GatewayClass objects with their owners.
   This needs a rule in the planner and in `kix gc`, and it covers an object
   that an older build made. Recommended.
3. Leave it to the guide, as now.
