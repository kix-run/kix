+++
kind = "security"
packages = ["grafana"]
cve = [
  "CVE-2026-107561",
  "CVE-2026-88960",
  "CVE-2026-97033",
  "CVE-2026-97034",
  "CVE-2026-97035",
  "CVE-2026-97036",
  "CVE-2026-97037",
  "CVE-2026-97038",
  "CVE-2026-97039",
  "CVE-2026-97040",
  "CVE-2026-97041",
]
+++
`grafana` runs Grafana 13.3.2 (was 13.3.1). Grafana 13.3.2 fixes CVE-2026-107561 and CVE-2026-88960, as its release notes list them. The image is also built with Go 1.27.4, which fixes nine CVEs in the Go toolchain, CVE-2026-97033 through CVE-2026-97041.
