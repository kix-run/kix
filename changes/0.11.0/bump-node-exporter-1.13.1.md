+++
kind = "security"
packages = ["node-exporter"]
cve = ["CVE-2026-56853", "CVE-2026-56860", "CVE-2026-56862", "CVE-2026-78659", "CVE-2026-78663", "CVE-2026-78667", "CVE-2026-78669", "CVE-2026-94439", "CVE-2026-94440", "CVE-2026-97031", "CVE-2026-97032", "CVE-2026-97054"]
+++
`node-exporter` now runs node_exporter v1.13.1 (was v1.12.1). The new image is built with Go 1.27.4 (was Go 1.26.5), which fixes vulnerabilities in the HTTP server, TLS, and header parsing code that node_exporter uses to serve metrics. node_exporter v1.13.1 also fixes a panic in the textfile collector and wrapping `device_unused_bytes` values in the btrfs collector. The first deploy restarts each node-exporter pod once. node_exporter keeps no state, so to go back, deploy the previous Kix version.
