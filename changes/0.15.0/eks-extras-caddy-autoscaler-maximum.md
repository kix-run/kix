+++
kind = "changed"
packages = ["experimental/caddy"]
+++
At availability `"zone"`, `hpa.maxReplicas` of `caddy` now defaults to the number of replicas that the declared zones can hold instead of 10. That is one replica per zone, unless `instances.<namespace>.<name>.replicasPerDomain` allows more. The pods above that number never started. To run more, set `instances.<namespace>.<name>.availability = "node"` and `hpa.maxReplicas`.
