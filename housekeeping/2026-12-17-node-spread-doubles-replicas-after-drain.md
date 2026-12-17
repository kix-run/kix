# 2026-12-17 · `kix/lib/core/availability.nix` · At level `node`, a drain moves an evicted replica onto a node that already runs one, and it stays there.

`spreadConstraints` sets `nodeTaintsPolicy = "Honor"` so tainted control-plane
nodes do not count as empty domains. A cordon is a taint too
(`node.kubernetes.io/unschedulable`), so the drained node also stops counting.
With 3 replicas on 3 nodes, the evicted pod sees 2 domains holding 1 each, and
maxSkew 1 lets it join one. The scheduler never moves it back, so after the
node returns the set runs 2+1+0. On kind (1 tainted control plane, 3 workers)
a 3-replica Valkey with Sentinel ended with two pods, and two Sentinels, on one
worker: losing that node loses Sentinel quorum. The same holds for every
quorum StatefulSet at `node` (openbao, nats, garage, mayastor and vcluster
etcd, rabbitmq-cluster) and, by zone, at level `zone`.

A `minDomains` above any real domain count keeps the evicted pod Pending
whatever the node or replica count (checked on kind). The fix is that
constraint, a no-surge rollout for Deployments, and a per-workload
`replicasPerDomain` opt-out for sets that must outnumber the nodes.
