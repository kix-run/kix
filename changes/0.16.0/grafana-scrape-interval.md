+++
kind = "fixed"
packages = ["grafana", "experimental/prometheus"]
+++
Grafana's Prometheus datasource now says how often the metrics server scrapes, from the `out.scrapeInterval` of the `prometheusServer` dependency. Without it, Grafana assumed 15 seconds, and a panel that uses `$__rate_interval` could show gaps on a server that scrapes every 30 seconds. The first deploy after the upgrade restarts Grafana once. If you connect a metrics server with `kix.mkImport`, set `out.scrapeInterval` there, such as `"30s"`.
