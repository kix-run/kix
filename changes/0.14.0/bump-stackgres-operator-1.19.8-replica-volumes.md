+++
kind = "changed"
packages = ["experimental/stackgres-operator"]
+++
From StackGres 1.19.8, an `SGDbOps` of type `majorVersionUpgrade` deletes the PersistentVolumeClaims of the replicas after it upgrades the primary, and then creates the replicas again from the primary's data. It never deletes the PersistentVolumeClaim of the primary. If the upgrade fails and rolls back, the replicas keep their PersistentVolumeClaims.
