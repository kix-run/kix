+++
kind = "changed"
packages = ["victoria-metrics-operator"]
+++
When a VMAgent, VMAlert, or VMAlertmanager sets `http.listenAddr` in `configReloaderExtraArgs`, operator v0.76.0 moves its config-reloader to that port, and the network policies that let a VMAgent scrape the config-reloader now open that port in place of 8435.
