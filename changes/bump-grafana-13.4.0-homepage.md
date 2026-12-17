+++
kind = "changed"
packages = ["grafana"]
+++
Grafana 13.4.0, which `grafana` now deploys, shows the redesigned home page to every user, and lets every user star folders. The old home page layout is gone. To show a dashboard instead, set `default_home_dashboard_path` in the `[dashboards]` section of `settings`. Grafana 13.4.0 also deprecates the Jaeger trace exporter and Jaeger propagation in `[tracing.opentelemetry]` and plans to remove them in Grafana 14. If `settings` configures either, move to `[tracing.opentelemetry.otlp]` and W3C propagation.
