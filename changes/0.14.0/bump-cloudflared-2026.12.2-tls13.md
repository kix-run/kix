+++
kind = "changed"
packages = ["experimental/cloudflared"]
+++
`cloudflared` now requires TLS 1.3 for its connections to Cloudflare's network. Cloudflare's network supports TLS 1.3, so most connectors need no change. If a TLS-inspecting proxy or firewall handles the connector's traffic on TCP port 7844, check that it supports TLS 1.3 before you upgrade.
