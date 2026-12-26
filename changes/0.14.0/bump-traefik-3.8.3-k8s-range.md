+++
kind = "changed"
packages = ["experimental/traefik"]
+++
`traefik` now warns when `k8sVersion` is outside Kubernetes 1.36 to 1.38. The range was 1.35 to 1.37. Traefik's documentation says it supports the latest three Kubernetes minor versions, and Kubernetes 1.38 is now the newest. A cluster on 1.35 still builds, because no version is known to fail. Clusters that leave `k8sVersion` unset are not checked.
