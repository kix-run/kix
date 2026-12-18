+++
kind = "error"
library = ["cluster.availability.default", "cluster.capabilities.availabilityZones", "instances.<namespace>.<instance>.availability"]
id = "K8462"
permanent = true
+++
When using availability `"zone"`, set `cluster.capabilities.availabilityZones` to a list of two or more zone names, or lower `cluster.availability.default` (or the instance's `availability`) to `"node"`. Kix now fails the build with `[K8462]` when an active instance requests `"zone"` on a cluster whose `availabilityZones` is unset, empty, or contains only one zone (on a confirmed single-node cluster, Kix reports the single-node capability error instead). Previously, such clusters built with only a warning, omitting zone spread constraints and applying only best-effort spread across nodes.
