+++
kind = "changed"
packages = ["victoria-metrics-cluster", "victoria-metrics-agent"]
+++

`victoria-metrics-cluster` no longer renders the alert `VMStorageDown`, which could never fire: with every vmstorage down, no rule can be evaluated. Only the `Watchdog` heartbeat stops then, so send `Watchdog` to a service that reports when it stops.
