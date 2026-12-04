+++
kind = "error"
id = "K2061"
+++
Remove `hostIPC = true` from workloads deployed to clusters where `cluster.capabilities.privilegedContainers = false` (such as the `gke-autopilot` and `openshift` flavors), move the workload to a cluster that allows host namespaces, or set `cluster.capabilities.privilegedContainers = true` if your cluster allows them. Kix now checks `hostIPC` alongside `hostNetwork` and `hostPID` at build time instead of letting the cluster reject the pod during deploy.
