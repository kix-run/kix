+++
kind = "error"
library = ["instances.<namespace>.<instance>.replicasPerDomain", "instances.<namespace>.<instance>.surge"]
id = "K7981"
permanent = true
+++
Key every entry in `instances.<namespace>.<instance>.replicasPerDomain` and `instances.<namespace>.<instance>.surge` as `"<Kind>/<name>"` (for example, `"Deployment/api"`), or remove entries that do not match a workload in the instance. Kix stops the build with `[K7981]` when a `replicasPerDomain` key matches no Deployment or StatefulSet in the instance, or when a `surge` key matches no Deployment in the instance.
