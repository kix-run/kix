+++
kind = "added"
packages = ["experimental/otel-collector"]
+++
`otel-collector` takes an optional `priorityClass` dependency, which sets the PriorityClass of its pods. Wire it with `deps.priorityClass = ref.<namespace>.<instance>`. Without one, Kubernetes may stop the collector to make room for pods with a higher priority. If an instance in reach already has the alias `priorityClass`, the collector takes that class with this update, and its pods restart once.
