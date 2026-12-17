+++
kind = "changed"
packages = ["experimental/cloudflared"]
+++
`cloudflared` now allows egress on TCP port 443 to any address, as well as port 7844. From 2026.12.1, a connector fetches its edge settings from `api.cftunnel.com` (`api.fed.cftunnel.com` for FedRAMP) on TCP 443 before it connects, when Cloudflare has enrolled the tunnel's account in tunnel bootstrap, and it makes the same request after a region change. In a cluster that restricts egress, such a connector could not connect before this change.
