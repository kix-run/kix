+++
kind = "changed"
+++
When a cluster's `k8sVersion` is outside the Kubernetes versions tested with Kix, the build warning now explains that the Kubernetes version is untested and that builds and deploys may still work. Instead of suggesting a different version of Kix, the warning advises reviewing the plan before deploying, or moving the cluster to a supported Kubernetes version to clear the warning.
