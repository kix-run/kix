+++
kind = "silent"
packages = ["cnpg-cluster"]
+++
On a `cnpg-cluster` with two or more instances, deploy a new image and a change of `postgresql.parameters` one after the other, or set `extraSpec.primaryUpdateMethod = "restart"` to keep the old behavior. Such a cluster now sets `primaryUpdateMethod: switchover`. When a change needs new PostgreSQL pods, or changes a PostgreSQL parameter that needs a restart, CloudNativePG updates the replicas, promotes one of them, and then updates the old primary. Until now it restarted the primary in place and left the database down until PostgreSQL was ready again. After such a change, the primary is therefore another pod. This upgrade restarts no pod by itself. CloudNativePG refuses a single update that changes both the image and `postgresql.parameters` on such a cluster.
