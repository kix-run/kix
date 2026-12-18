+++
kind = "note"
library = ["kix.availability.spreadConstraints"]
+++
No configuration changes are required, though workloads will roll out once on the first deploy after upgrading. Kix updates the pod template of every multi-replica Deployment and StatefulSet (and any Deployment or StatefulSet without `spec.replicas`) at availability `node` or `zone`, triggering a one-pod-at-a-time rollout. Operator-managed pods in packages that call `kix.availability.spreadConstraints` also roll out once.
