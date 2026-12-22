+++
kind = "security"
packages = ["experimental/cloudflared"]
cve = ["CVE-2026-97044", "CVE-2026-97047", "CVE-2026-97048", "CVE-2026-97049", "CVE-2026-97050", "CVE-2026-97053"]
+++
`cloudflared` 2026.12.2 is built with Go 1.27.5, which fixes six security issues in the Go standard library. Five of them let a crafted request, response, or hostname use excessive CPU or memory (CVE-2026-97044, CVE-2026-97047, CVE-2026-97048, CVE-2026-97049, and CVE-2026-97050). The sixth could send an HTTPS request to a configured HTTPS proxy instead of its target, so the proxy could read the request (CVE-2026-97053).
