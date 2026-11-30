+++
kind = "security"
packages = ["experimental/spegel"]
cve = [
  "CVE-2026-97033",
  "CVE-2026-97034",
  "CVE-2026-97035",
  "CVE-2026-97036",
  "CVE-2026-97037",
  "CVE-2026-97038",
  "CVE-2026-97039",
  "CVE-2026-97040",
  "CVE-2026-97041",
  "CVE-2026-97042",
  "CVE-2026-97043",
  "CVE-2026-97054",
]
+++
`spegel` installs Spegel 0.8.2 instead of 0.8.1. Spegel 0.8.2 is built with Go 1.27.4, which fixes security issues in the Go standard library and toolchain, including cgo, the go command, the compiler, the linker, and `net/http`. Spegel's code and flags do not change, so the mirror configuration and the metrics stay the same.
