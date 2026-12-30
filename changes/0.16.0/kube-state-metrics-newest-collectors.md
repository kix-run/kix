+++
kind = "silent"
packages = ["kube-state-metrics"]
+++
On Kubernetes 1.36 or later, set `k8sVersion` on the cluster to keep the `kube_mutatingadmissionpolicy_*` and `kube_mutatingadmissionpolicybinding_*` metrics. `kube-state-metrics` now collects them only when `k8sVersion` is 1.36 or later. Before, it asked for them on every cluster without a `k8sVersion`, and those requests failed all the time where Kubernetes is older than 1.36.
