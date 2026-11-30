+++
kind = "changed"
packages = ["experimental/ingress-nginx", "experimental/envoy-gateway"]
+++
If your cluster uses `packages.experimental.ingress-nginx`, move its Ingress routes to Gateway API, for example with `packages.experimental.traefik` or `packages.experimental.envoy-gateway`. Existing clusters still build without changes, and Kix now warns when a cluster uses `ingress-nginx`: Kubernetes retired the project in March 2026 after v1.15.1, so it no longer receives security fixes. The description of `packages.experimental.envoy-gateway` now states that it creates a `Gateway` and `EnvoyProxy` served by `envoy-gateway-controller`, and does not install the Envoy Gateway controller or Gateway API CRDs itself.
