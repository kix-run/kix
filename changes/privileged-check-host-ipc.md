+++
kind = "error"
id = "K2061"
+++
The build now fails when a pod sets `hostIPC = true` on a cluster with `cluster.capabilities.privilegedContainers = false`, such as `gke-autopilot` and `openshift`, as it already did for `hostNetwork` and `hostPID`. The platform refuses such a pod at deploy time. Remove `hostIPC` from the pod spec, or deploy the workload to a cluster that allows host access.
