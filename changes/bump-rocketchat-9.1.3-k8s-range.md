+++
kind = "changed"
packages = ["experimental/rocketchat"]
+++
`rocketchat` now warns when `k8sVersion` is outside Kubernetes 1.35 to 1.38. Rocket.Chat's documentation asks for a Kubernetes version that the Kubernetes project currently supports, and these are the supported versions in January 2027. A cluster on another version still builds, because no version is known to fail. Clusters that leave `k8sVersion` unset are not checked.
