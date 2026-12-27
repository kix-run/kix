+++
kind = "changed"
packages = ["cnpg-cluster"]
+++
A `cnpg-cluster` with two or more instances now sets `primaryUpdateMethod: switchover`. When a change needs new PostgreSQL pods, CloudNativePG promotes an updated replica and then replaces the old primary, where it used to restart the primary in place and leave the database down until that pod was ready. This upgrade restarts no pod by itself. CloudNativePG refuses a single update that changes both the image and `postgresql.parameters` on such a cluster, so deploy those one after the other, or set `extraSpec.primaryUpdateMethod = "restart"` to keep the old behavior.
