+++
kind = "security"
packages = ["experimental/infisical-operator"]
cve = ["CVE-2026-78662", "CVE-2026-56855", "CVE-2026-78659", "CVE-2026-78660", "CVE-2026-78669", "CVE-2026-78663", "CVE-2026-97032", "CVE-2026-78661", "CVE-2026-97045"]
+++
`infisical-operator` now runs Infisical operator 0.11.20 instead of 0.11.19. The release updates golang.org/x/crypto to 0.59.0 and golang.org/x/net to 0.62.0, which fix CVE-2026-78662, CVE-2026-56855, CVE-2026-78659, CVE-2026-78660, CVE-2026-78669, CVE-2026-78663, CVE-2026-97032, CVE-2026-78661, CVE-2026-97045, and GO-2026-5932, which has no CVE id. The operator reads the objects 0.11.19 wrote, and the first deploy after you upgrade replaces the operator pod once.
