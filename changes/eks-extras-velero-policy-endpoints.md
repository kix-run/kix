+++
kind = "security"
packages = ["experimental/velero"]
workaround = "add `policyendpoints.networking.k8s.aws` to `excludedNamespaceScopedResources` in the `template` of each schedule and in the `spec` of each backup, or to `excludedResources` if you already use `includedResources`, `excludedResources`, or `includeClusterResources`."
+++
On Amazon EKS, a Velero backup contained the `PolicyEndpoint` objects that the VPC CNI writes from each `NetworkPolicy`. After a restore, the old copies stayed and could allow traffic that no `NetworkPolicy` allows. Backups from `schedules`, `out.mkBackup`, and `out.mkSchedule` now leave out these objects, the VPC CNI's `ClusterPolicyEndpoint`, and Cilium's `CiliumEndpointSlice` and `CiliumIdentity`. Backups that you already have still contain them: exclude these kinds when you restore one. If you restored a backup on EKS before, delete the copies. "Keep old network policy state out of a restore" in the Velero guide has the commands.
