+++
kind = "security"
packages = ["experimental/tempo"]
cve = ["CVE-2026-111497", "CVE-2026-116585", "CVE-2026-116586", "CVE-2026-116587", "CVE-2026-116591", "CVE-2026-128085", "CVE-2026-78661", "CVE-2026-97045"]
+++
`tempo` runs Tempo 3.1.2 instead of 3.1.1. Tempo 3.1.2 is built with Go 1.27.4 and updates the dependencies that its release notes list for security fixes: brotli, go-jose, klauspost/compress, the OpenTelemetry log SDK, `golang.org/x/net`, and `golang.org/x/crypto` (GO-2026-5932). It also fixes a race when status endpoints are read while user-configurable overrides reload. Your settings keep their meaning. The first deploy restarts the Tempo pod once and keeps the traces it holds. Upstream documents no way back to an older 3.1 release. In our test, Tempo 3.1.1 read the traces that 3.1.2 wrote, so to go back, deploy the previous Kix release.
