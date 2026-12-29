+++
kind = "fixed"
packages = ["kube-state-metrics"]
+++

`kube-state-metrics` collects the `kube_mutatingadmissionpolicy_*` and `kube_mutatingadmissionpolicybinding_*` metrics only when the cluster sets `k8sVersion` to 1.36 or later. Without a `k8sVersion` it asked for them on every cluster, and failed all the time where Kubernetes is older than 1.36. To keep them, set `k8sVersion`.
