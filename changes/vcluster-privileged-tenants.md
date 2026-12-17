+++
kind = "added"
packages = ["experimental/vcluster"]
+++
`packages.experimental.vcluster` now accepts `config.podSecurity = "privileged"` (`"baseline"` remains the default) so workloads inside a virtual cluster can run privileged pods, such as node agents, on host nodes. To enable it, set both `config.podSecurity = "privileged"` and `approve.createdPods.privileged = true` on the `vcluster` instance. Because vCluster creates the virtual cluster's pods in the host namespace, that approval sets the host namespace's Pod Security level (`pod-security.kubernetes.io/enforce`) to `"privileged"`. Without the approval, the build fails and prints the `approve` setting to add.
