+++
kind = "changed"
packages = ["experimental/nats"]
+++
`nats` now warns when a cluster's `k8sVersion` is outside Kubernetes 1.35 to 1.36, the versions upstream's NATS Helm chart tests on. NATS states no supported Kubernetes range of its own. The warning does not stop the build.
