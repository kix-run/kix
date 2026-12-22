+++
kind = "security"
packages = ["grafana"]
cve = ["CVE-2026-110329", "CVE-2026-111006", "CVE-2026-119063", "CVE-2026-130388", "CVE-2026-130389", "CVE-2026-130404", "CVE-2026-142621", "CVE-2026-97044", "CVE-2026-97047", "CVE-2026-97048", "CVE-2026-97049", "CVE-2026-97050", "CVE-2026-97053"]
+++
`grafana` runs Grafana 13.4.1 (was 13.4.0), which fixes seven CVEs in Grafana. Grafana has published details of only one so far, CVE-2026-111006: anyone who could reach Grafana could read credentials embedded in the URL of a plugin that Grafana installs at startup. The package turns off these installs, so this affects you only if you turned them on, for example with `settings.plugins.preinstall_disabled = false`, and put credentials in the URL of a plugin in `preinstall`, `preinstall_sync`, or `GF_INSTALL_PLUGINS`. In that case, replace those credentials after you upgrade. Grafana 13.4.1 is also built with Go 1.27.5, which fixes six CVEs in Go's standard library. The first deploy restarts the Grafana pod once. Grafana 13.4.1 does not change the database schema, and Grafana 13.4.0 still reads the database afterwards, so you can go back by deploying the previous package.
