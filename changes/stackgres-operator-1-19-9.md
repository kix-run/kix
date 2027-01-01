+++
kind = "security"
packages = ["experimental/stackgres-operator"]
+++
`experimental/stackgres-operator` moves from StackGres 1.19.8 to 1.19.9. Upstream's [release notes](https://gitlab.com/ongresinc/stackgres/-/releases/1.19.9) list what it fixes and what to check after the upgrade. The operator Pod restarts once. Each existing `SGCluster` keeps running on its PostgreSQL version and reports `PendingRestart`. Upstream asks you to restart each `SGCluster` after the upgrade, for example with an `SGDbOps` of type `restart`. 1.19.9 ships the same PostgreSQL versions as 1.19.8, with PgBouncer 1.26.2 and Patroni 4.1.6, and supports Kubernetes 1.38.
