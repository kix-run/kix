+++
kind = "added"
library = ["cluster.capabilities.podOwners"]
packages = ["experimental/clickhouse-cluster", "experimental/clickhouse-keeper"]
+++
`cluster.capabilities.podOwners = false` says that the cluster that runs the pods does not know which Deployment or StatefulSet owns them, as on the host of a virtual cluster. A PodDisruptionBudget with `maxUnavailable` then stops every node drain. With `false`, Kix writes `minAvailable` as a number, also for `clickhouse-cluster` and `clickhouse-keeper`, and warns about a package's own budget that it cannot change. With one replica the number is 0, so a budget left from a higher count cannot stop a drain.
