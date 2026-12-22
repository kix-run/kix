+++
kind = "changed"
packages = ["experimental/prometheus"]
+++
No configuration changes are needed; each sharded Prometheus pod restarts once on the first deploy after upgrading. When `extraSpec.shards` is greater than 1, the `prometheus` package now sets `additionalLabelSelectors = "OnShard"` on its topology spread constraints so the operator adds `operator.prometheus.io/shard` to each shard's selector. Replicas of the same shard stay on separate nodes or zones, while pods from different shards can share a node. Previously, all shards were spread as a single group, so two shards of two replicas at `node` availability required four nodes and left extra pods `Pending`.
