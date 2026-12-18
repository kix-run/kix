+++
kind = "error"
library = ["cluster.availability.default", "cluster.capabilities.availabilityZones", "instances.<namespace>.<instance>.availability"]
id = "K8462"
permanent = true
+++
At availability `zone`, set `cluster.capabilities.availabilityZones` to the names of the cluster's zones (two or more), or lower `cluster.availability.default` or the instance's `availability` to `"node"`. Kix now stops the build with `[K8462]` when an instance runs at `zone` on a cluster that declares no zones, an empty list, or only one zone. Previously such a cluster built with only a warning, and the workloads got no zone limit and only best-effort spread across nodes, which kept replicas apart less than `node` does.
