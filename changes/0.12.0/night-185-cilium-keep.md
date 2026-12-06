+++
kind = "changed"
packages = ["experimental/cilium"]
+++
No action is needed. When a `cilium` instance configures Cilium through a `HelmChartConfig` (such as `kube-system/rke2-cilium` on RKE2), removing the instance leaves that `HelmChartConfig` on the cluster: `kix deploy --prune`, the Kix operator, and `kix gc` no longer delete it. Keeping the object stops `helm-controller` from reinstalling Cilium with its chart defaults while pods are running. `kix plan` and `kix gc` list the object under `Kept on the cluster`; delete it with `kubectl` when you want to restore the chart defaults.
