+++
kind = "security"
packages = ["experimental/cloudflared"]
cve = ["CVE-2026-97044", "CVE-2026-97047", "CVE-2026-97048", "CVE-2026-97049", "CVE-2026-97050", "CVE-2026-97053"]
+++
`cloudflared` 2026.12.2 is built with Go 1.27.5, which fixes six security issues in the Go standard library. Five of them let a crafted request, response, or hostname use excessive CPU or memory (CVE-2026-97044, CVE-2026-97047, CVE-2026-97048, CVE-2026-97049, and CVE-2026-97050). The sixth affects only a connector that you configured to use an `https://` proxy: after an unencrypted HTTP request to a host, an HTTPS request to the same host could go to the proxy, which could read it (CVE-2026-97053).
