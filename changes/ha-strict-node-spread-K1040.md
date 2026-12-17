+++
kind = "error"
library = ["cluster.capabilities.availabilityZones"]
id = "K1040"
permanent = true
+++
At availability `zone`, Kix refuses a Deployment or StatefulSet with more replicas than its zones can hold, one per zone in `cluster.capabilities.availabilityZones`, because the rest would wait `Pending`. Before, five replicas over three zones built and ran two replicas in two of the zones. Lower the replica count, set `replicasPerDomain = { count; reason; }` so each zone may hold more, or set the instance's `availability` to `"node"`.
