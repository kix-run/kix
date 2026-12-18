+++
kind = "changed"
packages = ["experimental/prometheus"]
+++
No configuration changes are needed. With `extraSpec.shards` above 1, the `prometheus` package now spreads each shard's replicas apart instead of all shards' pods as one set: its topology spread constraints set `additionalLabelSelectors = "OnShard"`, so the operator adds each shard's `operator.prometheus.io/shard` label to the selector. Before, two shards of two replicas at `node` needed four nodes, and the pods beyond the node count stayed `Pending`. Each sharded Prometheus pod restarts once on the first deploy after upgrading.
