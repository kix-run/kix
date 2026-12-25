+++
kind = "security"
packages = ["harbor"]
workaround = "allow only Prometheus to reach port 8001 of the registry pods, or set `metrics.enabled = false` on the `harbor` instance and allow no pod to reach that port."
+++
The `harbor` registry pod now serves only `/metrics` on port 8001. Before, that port was the registry's debug listener, which also shows the registry's Redis settings with the password (`/debug/vars`) and Go profiles (`/debug/pprof`) without a login. It answered every pod that network policy let reach it, also with metrics off. It now answers inside the registry pod only, and is off when metrics are off. With metrics on, the registry pod has one more container, `metrics`, an nginx from `portal.image` that passes on `/metrics`; `registryMetrics.resources` sets its requests and limits. The registry's Service, ServiceMonitor, and alerts stay the same. On the first deploy after the upgrade, the registry pods restart once. If pods other than Prometheus, core, and jobservice could reach the port, change the Redis password.
