+++
kind = "fixed"
packages = ["experimental/stackgres-operator"]
+++
`experimental/stackgres-operator` moves from StackGres 1.19.7 to 1.19.8. On an `SGCluster` with synchronous replication, an `SGDbOps` of type `restart`, `securityUpgrade`, or `minorVersionUpgrade` could wait forever, because the operator asked Patroni to switch over to a replica that was not the synchronous standby. The operator now switches over to the synchronous standby. After an `SGDbOps` of type `majorVersionUpgrade`, Pods no longer stay in `PendingRestart`, and they start again after their node restarts. 1.19.8 ships the same PostgreSQL versions as 1.19.7. The operator Pod restarts once. Each existing `SGCluster` keeps running and reports `PendingRestart` until you restart its Pods. Upstream asks for an `SGDbOps` of type `securityUpgrade` on each `SGCluster` after an operator upgrade, and type `restart` also works for this release. You can go back to 1.19.7.
