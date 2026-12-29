+++
kind = "fixed"
packages = ["experimental/caddy"]
+++

`caddy` takes the autoscaler's `hpa.minReplicas` from `replicas` when `replicas` is set. Before, the autoscaler scaled `replicas = 5` down to 1 or 2 when there was little traffic.
