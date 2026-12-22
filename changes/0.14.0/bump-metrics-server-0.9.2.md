+++
kind = "security"
packages = ["experimental/metrics-server"]
cve = [
  "CVE-2026-78659",
  "CVE-2026-78660",
  "CVE-2026-78663",
  "CVE-2026-78669",
  "CVE-2026-81870",
  "CVE-2026-84304",
  "CVE-2026-84445",
  "CVE-2026-93450",
  "CVE-2026-97032",
  "CVE-2026-97044",
  "CVE-2026-97047",
  "CVE-2026-97048",
  "CVE-2026-97049",
  "CVE-2026-97053",
  "CVE-2026-97054",
  "CVE-2026-128085",
  "CVE-2026-128086",
]
workaround = "Set `image.tag` to `v0.9.2` and `image.digest` to `sha256:4d9d1c00911c693b5c17f5306c76955822a9c4b822ae6e8d37ff6829b5eadbd1` on the `metrics-server` instance."
+++
`metrics-server` now runs metrics-server 0.9.2 instead of 0.9.1. The new release builds with Go 1.26.12 and newer libraries, which fixes 17 CVEs in code that the 0.9.1 image contains. Most of them let a client or a server on the other end of an HTTP or gRPC connection crash the process or use up its CPU or memory. The flags, permissions, and metrics API stay the same. The first deploy after you upgrade restarts the metrics-server pods once. To go back to 0.9.1, deploy the previous Kix version, which reopens these CVEs.
