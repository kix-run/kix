+++
kind = "security"
packages = ["experimental/prometheus"]
cve = ["CVE-2026-111943", "CVE-2026-78661", "CVE-2026-97045"]
+++
`prometheus` now runs Prometheus 3.17.0 (was 3.16.0), which fixes security issues. Upstream moved its build to a Go release that fixes CVE-2026-111943, and to `golang.org/x/net` v0.62.0, which fixes CVE-2026-78661 and CVE-2026-97045. The web UI no longer follows `..` segments in the query string of the `/graph` redirect to another address, an open redirect with no CVE. The release also fixes several ways the server could lose samples while it replays its write-ahead log after a restart. The first deploy restarts each Prometheus pod once, and the server keeps the data it had. To go back, run `kix rollback` or deploy the previous Kix version.
