+++
kind = "note"
packages = ["experimental/loki"]
+++
On the first deploy after the upgrade, every `loki` instance restarts its pods once: they gain the label `app.kubernetes.io/component: single-binary`, and the Service named after the instance selects by it, so that Service no longer selects the pods of a `loki-microservices` instance under the same name. Deploy each `loki` instance once with this version before you move it to `loki-microservices`.
