+++
kind = "silent"
packages = ["experimental/cdi"]
+++
If you use `experimental/cdi` on Kubernetes older than 1.35 and import a DataVolume with `pullMethod = "node"`, switch to `pullMethod = "pod"` or enable the `ImageVolume` feature gate on the API server and kubelets (Kubernetes 1.33 and 1.34). CDI v1.67.0 mounts `pullMethod = "node"` imports as Kubernetes image volumes, which Kubernetes enables by default starting in 1.35. CDI v1.67.0 also populates the `StorageProfile` for the `rancher.io/local-path` provisioner used by kind and k3s, so DataVolumes on that provisioner bind without `storage.accessModes`. Kix now warns when `k8sVersion` is outside 1.36 to 1.37 (the Kubernetes versions CDI v1.67.0 tests), instead of 1.35 to 1.36.
