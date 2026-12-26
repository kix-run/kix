+++
kind = "added"
packages = ["experimental/traefik"]
+++
`terminationGracePeriodSeconds` sets how long a Traefik pod may take to stop, 30 seconds by default as before. Behind a cloud load balancer, raise it together with Traefik's `transport.lifeCycle.requestAcceptGraceTimeout` in `extraArgs`, so that a stopping pod still answers the connections that the load balancer sends to it.
