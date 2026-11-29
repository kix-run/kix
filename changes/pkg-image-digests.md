+++
kind = "note"
packages = ["victoria-metrics-agent", "victoria-metrics-alert", "victoria-metrics-operator", "experimental/cloudflared", "experimental/dns-exporter", "experimental/filebrowser", "experimental/smartctl-exporter", "experimental/vaultwarden"]
+++
No configuration changes are needed. On the first deploy after you upgrade, pods in `victoria-metrics-agent`, `victoria-metrics-alert`, `victoria-metrics-operator`, `cloudflared`, `dns-exporter`, `filebrowser`, `smartctl-exporter`, and `vaultwarden` that use the package's default image restart once. Those defaults still run the same image versions, now written with their registry host and `sha256` digest. `vaultwarden` also moves its BusyBox init container to a new `init.image` option with a pinned default, so `vaultwarden` pods with `initChownData = true` restart once even when `image` is set.
