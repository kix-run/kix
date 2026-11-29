+++
kind = "changed"
+++
When a cluster's `k8sVersion` is outside Kix's supported Kubernetes range, the build warning now states that the version is untested with Kix, that each package's Kubernetes version checks still run, and that deploys may still work. It recommends reviewing the `kix plan` output before deploying, or moving the cluster to a supported Kubernetes version to clear the warning.
