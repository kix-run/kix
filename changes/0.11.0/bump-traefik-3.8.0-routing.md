+++
kind = "changed"
packages = ["experimental/traefik"]
+++
`traefik` runs Traefik 3.8, which changes how it serves Gateway API routes. A request now goes only to the routes of the Gateway listener whose hostname matches it best, so a route attached to a wildcard listener no longer answers for a hostname that a more specific listener names. A request whose TLS server name and `Host` header pick different HTTPS listeners gets `421 Misdirected Request`. HTTPRoute `retry`, the request `timeouts.backendRequest`, the `RequestMirror` and `CORS` filters, and `BackendTLSPolicy` for gRPC and TLSRoute backends now take effect. Traefik selects its GatewayClass by name instead of by label, so `extraArgs` now refuses `--providers.kubernetesGateway.gatewayClass` as well as `labelSelector`. Its ClusterRole drops the `get` verb and gains read access to `ListenerSet`, `TCPRoute`, and `ClusterTrustBundle` objects.
