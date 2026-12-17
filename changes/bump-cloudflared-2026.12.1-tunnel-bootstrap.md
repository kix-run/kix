+++
kind = "changed"
packages = ["experimental/cloudflared"]
+++
No configuration changes are needed. When `networkPolicy.enable = true`, the generated network policy for `cloudflared` now allows outbound TCP traffic on port 443 to external addresses, in addition to TCP and UDP on port 7844. Starting in cloudflared 2026.12.1, connectors for accounts that Cloudflare has enrolled in tunnel bootstrap fetch their edge settings from `api.cftunnel.com` (`api.fed.cftunnel.com` for FedRAMP) on TCP port 443 before connecting. Connectors also make this request after a region change. Previously, the generated network policy blocked port 443, so those requests failed and the connector could not connect.
