+++
kind = "note"
library = ["kix.availability.spreadConstraints"]
+++
The first deploy after you upgrade changes the pod template of every Deployment and StatefulSet with more than one replica, or without `spec.replicas`, at availability `node` or `zone`, so each rolls out once, one pod at a time. Pods of operator-managed workloads whose package uses `kix.availability.spreadConstraints` roll out once too. You do not need to do anything.
