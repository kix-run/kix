+++
kind = "fixed"
+++
`kix check` no longer warns that losing a node causes downtime (`library.singleReplica`) for a Deployment or StatefulSet with `spec.replicas = 0`. A workload scaled to zero runs no pods, so there is nothing to lose. A workload with one replica still gets the warning.
