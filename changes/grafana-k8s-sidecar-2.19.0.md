+++
kind = "security"
packages = ["grafana"]
cve = ["CVE-2026-119586"]
+++
`grafana` now runs k8s-sidecar 2.19.0 (was 2.14.3) in the containers that load dashboards and data sources (`sidecar.image`). The new image updates its operating system packages and Python libraries to versions with security fixes. If the Kubernetes API answers with HTTP 429, 502, 503, or 504 while a sidecar starts, the sidecar tries again instead of exiting. If the download of a dashboard named by a `*.url` key fails, the sidecar keeps the copy it already has instead of emptying the file. The first deploy restarts the Grafana pod once.
