+++
kind = "note"
packages = ["kube-state-metrics"]
+++
On the first deploy after the upgrade, `kube-state-metrics` restarts once, because its pod mounts the new custom resource configuration. No action is needed. Its ServiceAccount gains a second ClusterRole, `<instance>-custom-resources`, with `list` and `watch` on `customresourcedefinitions` and on the custom resource kinds it reports. Its default memory request rises from `64Mi` to `128Mi`, because it now keeps every CustomResourceDefinition of the cluster in memory. The limit stays at `256Mi`. If you set `resources` yourself, check that the limit leaves room for about 55 MiB more on a cluster with 130 CustomResourceDefinitions.
