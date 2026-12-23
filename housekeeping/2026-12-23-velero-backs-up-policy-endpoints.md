# 2026-12-23 · `kix/packages/experimental/velero` · On EKS, a Velero backup contains the VPC CNI's `PolicyEndpoint` objects, and a restore leaves copies that allow traffic.

The VPC CNI writes a `PolicyEndpoint` for each NetworkPolicy. Velero restores
them without an owner, next to the ones the controller creates anew, and
nothing removes them. The node agent obeys such a copy: on a live cluster, a
hand-made `PolicyEndpoint` without an owner opened a server that no policy
allowed, although it held an old pod address, because the agent matches the pod
by name. The Velero page tells users to exclude the kind. `mkBackup` and
`mkSchedule` could do it for them.
