+++
kind = "silent"
packages = ["experimental/cloudflared"]
+++
From 2026.12.1, `cloudflared` fetches its edge settings from `api.cftunnel.com` (`api.fed.cftunnel.com` for FedRAMP) on TCP 443 before it connects, when tunnel bootstrap is on for the tunnel's account. This package declares egress only to port 7844, so a cluster that restricts egress must allow TCP 443 to those hosts, or the connectors retry the request and never connect. The connector logs show `Bootstrap request failed` in that case. The 2026.12.0 image makes no such request at startup, so to go back, set `image.tag` and `image.digest` to the 2026.12.0 image.
