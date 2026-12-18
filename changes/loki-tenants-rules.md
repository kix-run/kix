+++
kind = "added"
packages = ["experimental/loki"]
+++
`loki` adds tenants and ruler rules. `tenants.enabled` makes Loki require an `X-Scope-OrgID` header on every request (`auth_enabled`), and `tenants.overrides.<tenant>` sets one tenant's limits, retention included, in Loki's runtime config file, which Loki reloads without a restart. `rules.<tenant>.<file>` holds rule groups that the ruler reads from local files. Alerting rules go to a new optional `alertmanager` dependency, and recording rules go through remote write to a new optional `prometheusServer` dependency's `out.remoteWriteUrl`. Without `rules`, neither dependency changes anything. With `rules` and a `prometheus` dependency, three alerts cover the ruler: `LokiRuleEvaluationFailing`, `LokiRulerNoAlertmanager`, and `LokiRulerRemoteWriteBehind`. The instance's `out` now passes `kix.contracts.loki` and adds `pushUrl` and `tenants`.
