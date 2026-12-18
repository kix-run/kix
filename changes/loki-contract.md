+++
kind = "added"
packages = ["grafana", "experimental/loki-logs"]
library = ["kix.contracts.loki"]
+++
A stable `kix.contracts.loki` describes a Loki: `serviceUrl` (required), and `pushUrl`, `version`, and `tenants` (optional on a `kix.mkImport`). `grafana` and `loki-logs` now check their `loki` dependency against it, and a `kix.mkImport` that sets only `serviceUrl` keeps working. When the Loki has tenants on, `loki-logs` refuses each agent that names no `sinks.loki.tenant_id`, and `grafana` sends the new `lokiDatasource.tenants` option as the `X-Scope-OrgID` header, one tenant or several joined with `|`.
