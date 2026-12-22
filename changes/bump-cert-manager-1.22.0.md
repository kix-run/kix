+++
kind = "security"
packages = ["experimental/cert-manager"]
cve = ["CVE-2026-97054", "CVE-2026-97044", "CVE-2026-97047", "CVE-2026-97048", "CVE-2026-97049", "CVE-2026-97053", "CVE-2026-97045", "CVE-2026-78661", "CVE-2026-116585", "CVE-2026-116586", "CVE-2026-116587", "CVE-2026-128085", "CVE-2026-128086"]
workaround = "Set `image.tag` to `v1.21.4` on the `cert-manager` instance. The package's other images follow that tag. Remove the setting when you upgrade, because this release accepts only v1.22 tags."
+++
`cert-manager` now runs cert-manager v1.22.0 (was v1.21.3). Its images are built with Go 1.27.5 and newer versions of `golang.org/x/net`, `go-jose`, and OpenTelemetry, which fixes the listed CVEs in those libraries. Most of them let crafted input crash a program or use too much CPU or memory. CVE-2026-97053 concerns controllers that reach their issuers through an `https://` proxy, set with `HTTPS_PROXY` in `env`: the proxy could read some HTTPS requests. The first deploy after you upgrade restarts the controller, webhook, and cainjector pods once and runs the API check Job again.
