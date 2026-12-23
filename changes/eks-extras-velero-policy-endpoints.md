+++
kind = "fixed"
packages = ["experimental/velero"]
+++
Velero backups from `schedules`, `out.mkBackup`, and `out.mkSchedule` no longer contain the `PolicyEndpoint` objects that the Amazon VPC CNI creates on EKS. After a restore, copies of these objects stayed in the namespace and could allow traffic that no `NetworkPolicy` allows. If you restored a namespace on EKS before, delete its `PolicyEndpoint` objects that have no `ownerReferences`.