+++
kind = "fixed"
packages = ["experimental/cloudflared"]
+++
When `networkPolicy.enable = true`, `cloudflared` (`packages.experimental.cloudflared`) now allows outbound TCP and UDP traffic to external addresses on port 7844 so the connector can reach Cloudflare's network and open its tunnel. Previously, the generated network policy blocked port 7844. On the next deploy, Kix also removes `spec.lifecycle: stateless` from the instance's `PackageInstance` resource because `cloudflared` no longer sets `lifecycle = "stateless"` in its package metadata. Kix already treats packages as stateless unless they set `lifecycle = "stateful"`, so deploy behavior is unchanged.
