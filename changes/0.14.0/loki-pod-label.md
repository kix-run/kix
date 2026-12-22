+++
kind = "note"
packages = ["experimental/loki"]
+++
On the first deploy after the upgrade, every `loki` instance restarts its pods once: they gain the label `app.kubernetes.io/component: single-binary`, and the Service named after the instance selects by it, so that Service no longer selects the pods of a `loki-microservices` instance under the same name. The network policies Kix derives for the callers of that Service, such as `grafana` and `loki-logs`, select the pods by the same label, and Kix applies them after the pods have restarted. The scrape policies of a Prometheus server keep selecting every pod of the StatefulSet, so Prometheus scrapes the pods that have not restarted yet throughout the deploy. Deploy each `loki` instance once with this version before you move it to `loki-microservices`.
