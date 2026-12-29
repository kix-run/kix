+++
kind = "changed"
packages = ["echo-server", "experimental/caddy", "experimental/cloudflared", "experimental/dns-exporter", "experimental/filebrowser", "experimental/smartctl-exporter", "experimental/vaultwarden"]
+++

`caddy`, `cloudflared`, `dns-exporter`, `echo-server`, `filebrowser`, `smartctl-exporter`, and `vaultwarden` do not mount a Kubernetes token, because none of them calls the API server. Their pods restart once with this update. A `caddy` image of your own with a module that calls the API server needs `automountServiceAccountToken = true` through `partsOverlays`.
