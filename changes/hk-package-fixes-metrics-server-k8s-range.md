+++
kind = "changed"
packages = ["experimental/metrics-server"]
+++
`metrics-server` now builds when `k8sVersion` is Kubernetes 1.30 to 1.33, and shows a warning. It stopped the build before. metrics-server's README lists Kubernetes 1.34 and later as supported by 0.9.x, but no failure on 1.30 to 1.33 is known.
