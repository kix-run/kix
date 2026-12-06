+++
kind = "changed"
packages = ["experimental/cilium"]
+++
No changes are needed. On RKE2, removing a `cilium` instance no longer deletes the `HelmChartConfig` `kube-system/rke2-cilium` that it writes, so helm-controller does not reinstall RKE2's Cilium with its chart defaults under running pods. `kix plan` lists the object as kept. Delete it with `kubectl` when you want RKE2's defaults back.
