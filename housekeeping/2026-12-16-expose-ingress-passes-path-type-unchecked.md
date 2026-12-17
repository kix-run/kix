# 2026-12-16 · `kix/lib/vocab/expose.nix` · The Ingress branch of `kix.expose` writes a `paths` entry's `pathType` into the Ingress unchecked.

The Gateway branch maps each `pathType` through `gatewayPathType`, which refuses a value it does not know. The Ingress branch copies `p.pathType or "Prefix"` as is. An author who passes the Gateway API name `"PathPrefix"` or a typo builds without a warning, and the API server rejects the Ingress at deploy.
