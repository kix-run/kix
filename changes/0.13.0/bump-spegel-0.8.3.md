+++
kind = "security"
packages = ["experimental/spegel"]
cve = [
  "CVE-2026-135388",
  "CVE-2026-135389",
  "CVE-2026-135390",
  "CVE-2026-135391",
  "CVE-2026-135392",
  "CVE-2026-135393",
]
+++
`spegel` installs Spegel 0.8.3 instead of 0.8.2. Spegel 0.8.3 builds with pion/dtls 3.1.14 instead of 3.1.4, which fixes security issues in that DTLS library, including client authentication bypasses and handshake denial of service. Spegel's flags, metrics, and mirror configuration stay the same.
