+++
kind = "changed"
packages = ["experimental/openbao"]
+++
`openbao` now warns when `k8sVersion` is outside Kubernetes 1.36 to 1.38. It warned outside 1.35 to 1.37 before. OpenBao supports the three newest Kubernetes minor releases, and Kubernetes 1.38 came out the day before OpenBao 2.7.4. A cluster on Kubernetes 1.35 gets the warning and still builds, because no version is known to fail.
