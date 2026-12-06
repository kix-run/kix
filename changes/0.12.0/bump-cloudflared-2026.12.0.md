+++
kind = "changed"
packages = ["experimental/cloudflared"]
+++
`cloudflared` now runs 2026.12.0 (was 2026.11.2). When the edge rejects a connection because the tunnel is at its connection limit, the connection now stops and is not retried; 2026.11.2 retried it with back-off. If all of a connector's connections stop this way, the pod exits and Kubernetes restarts it. If this happens, lower `replicas` so the connectors together stay within the tunnel's limit. The first deploy also replaces each connector pod once. To go back, set `image.tag` and `image.digest` to the 2026.11.2 image, or deploy the previous Kix version.
