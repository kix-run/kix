+++
kind = "changed"
packages = ["experimental/cert-manager"]
+++
`cert-manager` now warns when `k8sVersion` is outside Kubernetes 1.34 to 1.38 (was 1.33 to 1.36), the versions cert-manager v1.22 lists as supported. The build still succeeds because no version is known to fail.
