+++
kind = "security"
packages = ["victoria-metrics-operator"]
cve = ["CVE-2026-97033", "CVE-2026-97034", "CVE-2026-97035", "CVE-2026-97036", "CVE-2026-97037", "CVE-2026-97038", "CVE-2026-97039", "CVE-2026-97040", "CVE-2026-97041", "CVE-2026-97042", "CVE-2026-97043", "CVE-2026-97054"]
+++
`victoria-metrics-operator` now runs operator v0.76.0 (was v0.75.2), which upstream builds with Go 1.27.4 for that release's security fixes, and ships the CRD schemas from that release. It adds the `VMEstimator` CRD and lets the operator manage it, because the operator now stops at startup when that CRD or its grants are missing. The first deploy restarts the operator, and the operator restarts each VMAgent, VMAlert, and VMAlertmanager pod once because their config-reloader image moves to v0.76.0. To go back, run `kix rollback` or deploy the previous Kix version.
