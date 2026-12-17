+++
kind = "error"
id = "K3665"
packages = ["experimental/traefik"]
permanent = true
+++
`traefik` now needs Gateway API v1.7.0 or later, with the `ListenerSet` and `TCPRoute` CRDs. Traefik 3.8 watches both kinds and loads no routes until the cluster serves them. If you use the `gateway-api` package, you need to change nothing, because it already installs v1.7.0. If your Kubernetes provider installs the Gateway API CRDs and a `kix.mkImport` declares them, upgrade those CRDs to v1.7.0 or later, set the import's `out.version` to match, and add `crds` entries for `ListenerSet` (plural `listenersets`) and `TCPRoute` (plural `tcproutes`), both at version `v1`. Until then, the build stops with an error that names this id:
