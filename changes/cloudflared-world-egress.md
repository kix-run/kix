+++
kind = "fixed"
packages = ["experimental/cloudflared"]
+++
When `networkPolicy.enable = true`, `cloudflared` (`packages.experimental.cloudflared`) now allows outbound TCP and UDP traffic to external addresses on port 7844 so the connector can reach Cloudflare's network and open its tunnel. Previously, the generated network policy blocked port 7844. The package also no longer sets `lifecycle = "stateless"`, which is the default, so the deploy removes `spec.lifecycle: stateless` from the instance's `PackageInstance`. Nothing else changes.
