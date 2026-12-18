+++
kind = "error"
library = ["cluster.capabilities.availabilityZones"]
id = "K1040"
permanent = true
+++
At availability `zone`, if a Deployment or StatefulSet requests more replicas than the cluster's declared zones can hold, lower its replica count, set `replicasPerDomain = { count; reason; }` on the workload or `instances.<namespace>.<instance>.replicasPerDomain."<Kind>/<name>"` to allow multiple replicas per zone, or set the instance's `availability` to `"node"`. Kix now limits each zone in `cluster.capabilities.availabilityZones` to one replica by default (or `replicasPerDomain.count`) and stops the build with `[K1040]` when extra replicas would stay `Pending`. Previously, extra replicas built without an error and shared zones.
