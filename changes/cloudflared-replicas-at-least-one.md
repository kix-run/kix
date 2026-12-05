+++
kind = "error"
id = "K1277"
packages = ["experimental/cloudflared"]
+++
`cloudflared` now refuses a `replicas` value below 1. Set `replicas` to 1 or more, or remove the instance to stop the tunnel. Before, 0 built a Deployment with no connector, and a negative number failed only at deploy.
