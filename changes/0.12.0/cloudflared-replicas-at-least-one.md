+++
kind = "error"
id = "K1277"
packages = ["experimental/cloudflared"]
permanent = true
+++
If a `cloudflared` instance sets `replicas` below `1`, set `replicas` to `1` or higher, omit `replicas` to use the default, or remove the instance to stop the tunnel. Kix now stops the build when `replicas` is less than `1`. Previously, `0` built a `Deployment` with no connector pods, and negative values failed only at deploy time.
