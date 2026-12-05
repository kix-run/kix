+++
kind = "silent"
packages = ["experimental/smartctl-exporter"]
+++
If you run a `smartctl-exporter` instance under a name other than `smartctl-exporter`, update any custom dashboards or alerts that match `service="smartctl-exporter-prometheus-smartctl-exporter"` to use `service="<instance>-prometheus-smartctl-exporter"`. Instances named `smartctl-exporter` keep their existing resource names and metric labels. `smartctl-exporter` now names its `DaemonSet`, `Service`, and `ServiceAccount` after the instance (`<instance>-prometheus-smartctl-exporter`), so multiple instances can run in the same namespace without colliding. The package's built-in alerts update automatically.
