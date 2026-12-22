+++
kind = "security"
packages = ["experimental/datadog-operator", "experimental/datadog-agent"]
cve = ["CVE-2026-97044", "CVE-2026-97047", "CVE-2026-97048", "CVE-2026-97049", "CVE-2026-97053", "CVE-2026-128085", "CVE-2026-128086"]
+++
`datadog-operator` moves to Datadog Operator 1.33.0, from 1.32.0, and `datadog-agent` now requires a 1.33 operator. The new operator is built with Go 1.26.12, `golang.org/x/net` 0.64.0, and OpenTelemetry Go 1.47.0, which fix the CVEs in this record. Six of them let crafted input, such as a long header or hostname, make a Go program use too much CPU or memory. In the seventh, CVE-2026-97053, an HTTP client can reuse an HTTPS proxy connection for the wrong host.
