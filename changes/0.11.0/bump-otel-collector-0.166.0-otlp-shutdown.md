+++
kind = "fixed"
packages = ["experimental/otel-collector"]
+++
`otel-collector` no longer waits indefinitely on an OTLP request that a client left incomplete when it shuts down or reloads its configuration. Before, such a client could hold the pod in shutdown until Kubernetes killed it.
