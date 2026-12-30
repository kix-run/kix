+++
kind = "added"
packages = ["experimental/loki", "experimental/loki-microservices"]
+++
Loki takes an optional `priorityClass` dependency, which sets the PriorityClass of its pods, the gateway's too. Wire it with `deps.priorityClass = ref.<namespace>.<instance>`. Without one, Kubernetes may stop Loki to make room for pods with a higher priority. If an instance in reach already has the alias `priorityClass`, Loki takes that class with this update, and its pods restart once.
