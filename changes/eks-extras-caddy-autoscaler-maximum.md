+++
kind = "changed"
packages = ["experimental/caddy"]
+++
At availability `"zone"`, `hpa.maxReplicas` of `caddy` now defaults to the number of declared zones instead of 10. Each zone holds one replica, so the pods above that number never started. To run more, set `instances.<namespace>.<name>.availability = "node"` and `hpa.maxReplicas`.
