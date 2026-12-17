+++
kind = "security"
packages = ["experimental/clickhouse-operator"]
cve = ["CVE-2026-78659", "CVE-2026-78660", "CVE-2026-78661", "CVE-2026-78663", "CVE-2026-78669", "CVE-2026-97032", "CVE-2026-97045", "CVE-2026-56851", "CVE-2026-128085"]
+++
`clickhouse-operator` 0.28.0 builds the operator and its metrics exporter with Go 1.27.4, up from 1.26.8, `golang.org/x/net` 0.62.0, `golang.org/x/text` 0.43.0, and OpenTelemetry Go 1.47.0. Upstream lists these updates as fixes for the CVEs in this record and for several Go CVEs it does not name.
