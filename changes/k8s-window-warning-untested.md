+++
kind = "changed"
+++
When a cluster's `k8sVersion` is outside the Kubernetes versions this Kix release supports, the build warning now says the version is untested and that builds and deploys may still work. It no longer suggests switching to another version of Kix. The fix now asks you to review the plan before you deploy, and to move the cluster to a supported Kubernetes version to clear the warning.
