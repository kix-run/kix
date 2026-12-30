+++
kind = "security"
packages = ["victoria-metrics-alert"]
cve = ["CVE-2026-111943"]
+++
`victoria-metrics-alert` runs Alertmanager v0.35.1, which no longer trusts eight compromised eMudhra intermediate certificates when it connects to a receiver over TLS.
