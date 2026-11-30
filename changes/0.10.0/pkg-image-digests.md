+++
kind = "note"
packages = ["victoria-metrics-agent", "victoria-metrics-alert", "victoria-metrics-operator", "experimental/cloudflared", "experimental/dns-exporter", "experimental/filebrowser", "experimental/smartctl-exporter", "experimental/vaultwarden"]
+++
No configuration changes are needed. On the first deploy after you upgrade, pods in `victoria-metrics-agent`, `victoria-metrics-alert`, `victoria-metrics-operator`, `cloudflared`, `dns-exporter`, `filebrowser`, `smartctl-exporter`, and `vaultwarden` that use the default image restart once because those defaults now include the registry host and `sha256` digest (the image versions are unchanged). `vaultwarden` also moves its BusyBox init container to a new `init.image` option with a digest-pinned default, so `vaultwarden` pods with `initChownData = true` restart once even when `image` is set.
