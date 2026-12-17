+++
kind = "error"
library = ["instances.<namespace>.<instance>.replicasPerDomain", "instances.<namespace>.<instance>.surge"]
id = "K7981"
permanent = true
+++
Kix refuses an entry of `instances.<namespace>.<instance>.replicasPerDomain` that names no Deployment or StatefulSet of the instance, and an entry of `instances.<namespace>.<instance>.surge` that names no Deployment of the instance. Write the key as `<Kind>/<name>`, such as `"StatefulSet/valkey"`, or remove the entry.
