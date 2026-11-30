+++
kind = "fixed"
packages = ["victoria-metrics-agent", "victoria-metrics-alert", "victoria-metrics-cluster"]
+++
VictoriaMetrics 1.157.0 fixes regular expressions of the form `.+text.+` in relabeling rules and series filters, which missed a series when `text` came at the start of the matched string. For example, `foofoox` did not match `.+foo.+`. A relabeling rule with such an expression may now keep or drop series it skipped before. vmagent also reads the `vultr_sd_configs` field that the VictoriaMetrics operator writes for a VMScrapeConfig with `vultrSDConfigs`, so Vultr service discovery now finds targets.
