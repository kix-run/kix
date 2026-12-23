# 2026-12-23 · `kix/packages/experimental/velero` · A Velero backup of all namespaces with no resource filter may leave out ClusterRoles and other cluster-scoped objects.

Read in Velero 1.19.0's source, not tested. `ScopeIncludesExcludes.ShouldInclude`
(`pkg/util/collections/includes_excludes.go`) includes every cluster-scoped kind
only when the backup excludes nothing. The backup controller first adds
`volumesnapshots` and `volumesnapshotcontents` to the excluded kinds
(`modifyResourceIncludeExclude`), so that condition looks impossible to meet.
Velero 1.17 and 1.18 have the same two functions. Make a backup of a whole
cluster and list its contents. If the ClusterRoles are missing, the Velero guide
should tell the user to set `includeClusterResources = true`.
