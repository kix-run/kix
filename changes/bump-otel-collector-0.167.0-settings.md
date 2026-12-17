+++
kind = "silent"
packages = ["experimental/otel-collector"]
+++
`otel-collector` runs OpenTelemetry Collector Contrib 0.167.0, which refuses to start with some `settings` that 0.166.0 accepted. Kix builds such an instance without an error, and the new pods then fail to start. Before you upgrade, check the instance's `settings`. A receiver `tls` block that sets `ca_file` or `ca_pem` must also set `client_ca_file` to verify client certificates, or drop `ca_file`, because servers never used it. Upstream lets you keep the old behaviour for now with `extraArgs = [ "--feature-gates=-pkg.configtls.ValidateServerCAFile" ]`. Write a `filter` processor's conditions in OTTL instead of the removed `include` and `exclude` keys. Remove `add_metric_suffixes` from a `prometheus` exporter. Remove `connector.routing.defaultErrorModeIgnore` from any `--feature-gates` value in `extraArgs`. To go back, deploy the previous Kix version. The collector keeps no data, so going back needs no other step.
