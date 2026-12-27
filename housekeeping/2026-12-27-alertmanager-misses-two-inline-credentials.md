# 2026-12-27 · `kix/packages/stable/victoria-metrics-alert/alertmanager-inline-secrets.nix` · The Alertmanager packages accept two credentials written inline.

`client_certificate_key` under `oauth2` and `secrets` under `http_headers` are
secret settings too (`config/http_config.go` in prometheus/common), and the
build takes them. `blackbox-exporter` refuses both. Refusing them here is a
breaking change, because such a configuration deploys and runs today.
