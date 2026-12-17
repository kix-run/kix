+++
kind = "error"
id = "K2061"
permanent = true
+++
On clusters where `cluster.capabilities.privilegedContainers = false` (such as the `gke-autopilot` and `openshift` flavors), remove `hostIPC = true` from workloads or move those workloads to a cluster that allows host namespaces. If your cluster does allow host namespaces, set `cluster.capabilities.privilegedContainers = true` instead. Kix now checks `hostIPC` alongside `hostNetwork` and `hostPID` during the build (and warns when `privilegedContainers` is unset) rather than letting Kubernetes reject the pod during deploy.
