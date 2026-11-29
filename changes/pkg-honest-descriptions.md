+++
kind = "changed"
packages = ["experimental/ingress-nginx", "experimental/envoy-gateway"]
+++
If your cluster uses `packages.experimental.ingress-nginx`, move its Ingress routes to Gateway API, for example with `packages.experimental.traefik`. Existing clusters still build without changes, and Kix now warns when a cluster uses it. The project receives no security fixes. Kubernetes retired ingress-nginx in March 2026 after v1.15.1. The description of `packages.experimental.envoy-gateway` now states that it creates `GatewayClass`, `Gateway`, and optional `EnvoyProxy` resources, and does not install the Envoy Gateway controller or Gateway API CRDs.
