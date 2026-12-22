+++
kind = "security"
packages = ["victoria-metrics-agent", "victoria-metrics-alert", "victoria-metrics-cluster"]
cve = ["CVE-2026-97044", "CVE-2026-97047", "CVE-2026-97048", "CVE-2026-97049", "CVE-2026-97050", "CVE-2026-97053"]
workaround = "Set `clusterVersion` to `v1.159.0-cluster` on the `victoria-metrics-cluster` instance. Set `image.tag` to `v1.159.0` on the `victoria-metrics-agent` instance with `image.digest` `sha256:0ee1ecd8af77abec18f81a3905ea92f8dca3480bdbc4d85f178bab3ad4ac621e`, and on the `victoria-metrics-alert` instance with `image.digest` `sha256:def50f99c54475118ef0d03f0f06e0675fed67a90e7eb5bcf9ead2f12a0c795c`."
+++
`victoria-metrics-agent`, `victoria-metrics-alert`, and `victoria-metrics-cluster` now run VictoriaMetrics 1.159.0, up from 1.158.0. Upstream builds it with Go 1.27.5 instead of 1.27.4, which fixes six CVEs in Go's standard library. Five of them let crafted HTTP headers, host names, trailers, or JSON use too much CPU time or memory. The sixth, CVE-2026-97053, can show HTTPS requests to an `https://` proxy that a component is configured to use. The images also move from Alpine 3.25.0 to 3.25.1. The first deploy restarts each vmagent, vmalert, vminsert, vmselect, and vmstorage pod once. To go back, deploy the previous Kix release. 1.158.0 reads the data 1.159.0 wrote.
