+++
kind = "added"
packages = ["grafana"]
+++
Grafana takes an optional `priorityClass` dependency, which sets the PriorityClass of its pod. Wire it with `deps.priorityClass = ref.<namespace>.<instance>`. Without one, Kubernetes may stop Grafana to make room for pods with a higher priority.
