+++
kind = "silent"
packages = ["experimental/smartctl-exporter"]
+++
`smartctl-exporter` now names its objects after the instance (`<instance>-prometheus-smartctl-exporter`), so two instances in one namespace no longer collide. An instance named `smartctl-exporter` keeps the names it had. An instance with another name gets a renamed DaemonSet, Service, and ServiceAccount, and the `service` label on its metrics changes to the new Service name, so update any dashboard or alert outside the package that selects the old `service` value.
