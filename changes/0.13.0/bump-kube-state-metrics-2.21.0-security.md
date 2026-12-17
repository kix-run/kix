+++
kind = "security"
packages = ["kube-state-metrics"]
cve = ["CVE-2026-56854"]
+++
`kube-state-metrics` now deploys kube-state-metrics 2.21.0, which builds with versions of `golang.org/x/crypto`, `golang.org/x/net`, gRPC, and OpenTelemetry that fix security issues, including CVE-2026-56854.
