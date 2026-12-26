+++
kind = "error"
packages = ["experimental/loki"]
id = "K8214"
permanent = true
+++
On `loki` instances, move `settings.limits_config.retention_period` to `retention.period` and `settings.limits_config.retention_stream` to `retention.streams`. Kix now stops the build if `settings.limits_config` sets either key. The new options write the same `config.yaml` fields and check at build time that retention periods are whole days (and at least `24h` per stream).
