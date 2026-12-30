+++
kind = "changed"
packages = ["grafana"]
+++
`grafana` now runs k8s-sidecar 2.19.0 (was 2.14.3) in the two containers that load dashboards and data sources (`sidecar.image`). If the Kubernetes API answers with HTTP 429, 502, 503, or 504 while a sidecar starts, the sidecar now tries again instead of exiting. If the download of a file named by a `*.url` key fails, the sidecar keeps the copy it already has. The first deploy restarts the Grafana pod once.
