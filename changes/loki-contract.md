+++
kind = "added"
packages = ["grafana", "experimental/loki-logs"]
library = ["kix.contracts.loki"]
+++
No configuration changes are required; existing `kix.mkImport` providers that set only `out.serviceUrl` continue to work. The new `kix.contracts.loki` contract validates Loki HTTP API providers with `serviceUrl` (required on consumers) and `pushUrl`, `version`, and `tenants` (`{ enabled; multiTenantQueries ? ; }`, required on providers and optional on `kix.mkImport`), along with `helpers.tenantsEnabled` and `helpers.validTenant`. `grafana` and `loki-logs` now validate `deps.loki` against this contract, and `loki-logs` pushes to `out.pushUrl` when set (falling back to `out.serviceUrl`). When `out.tenants.enabled` is `true`, `loki-logs` requires `sinks.loki.tenant_id` on every enabled log agent (`settings`, `hostAuth.settings`, and `apiServerAudit.settings`), and `grafana` requires the new `lokiDatasource.tenants` option and sends it as the `X-Scope-OrgID` header (joining multiple tenants with `|`, and refusing multiple tenants when `out.tenants.multiTenantQueries` is `false`). When `out.tenants.enabled` is `false`, `grafana` rejects `lokiDatasource.tenants`.
