+++
kind = "security"
packages = ["victoria-metrics-agent", "victoria-metrics-alert", "victoria-metrics-cluster"]
cve = ["CVE-2026-97033", "CVE-2026-97034", "CVE-2026-97035", "CVE-2026-97036", "CVE-2026-97037", "CVE-2026-97038", "CVE-2026-97039", "CVE-2026-97040", "CVE-2026-97041", "CVE-2026-97042", "CVE-2026-97043", "CVE-2026-97054"]
+++
`victoria-metrics-agent`, `victoria-metrics-alert`, and `victoria-metrics-cluster` now run VictoriaMetrics 1.157.0, up from 1.156.0. VictoriaMetrics 1.157.0 is built with Go 1.27.4, which fixes security issues in the Go compiler, linker, cgo, and the `net/http` package. The first deploy restarts each VictoriaMetrics pod once and keeps the stored data. Samples that vmagent has queued but not yet sent when its pod restarts are lost. To go back, deploy the previous Kix release: VictoriaMetrics 1.156.0 reads the data that 1.157.0 wrote.
