+++
kind = "error"
id = "K2638"
library = ["scorecard.exceptions", "scorecard.rules", "kix.rules"]
cli = ["kix check -o json"]
permanent = true
+++
In `scorecard.exceptions`, remove or replace any target field that no matched rule or warning supports. Examples include `instance` or `owner` on a `namespace` or `cluster` rule such as `security.hasNetworkPolicy`, and `container` on a `library.*` or `package.*` warning. Previously, Kix accepted these entries even though they could never match; it now stops the build with `[K2638]` and lists the valid target fields. Entries with `object` now also match `namespace` and `cluster` findings that set `kind` and `resource`, such as `{ rule = "architecture.noClusterDomainLiteral"; object = "ConfigMap/settings"; accept = true; reason = "..."; }`. Previously, those entries matched nothing and Kix reported them as unused.

If a script reads `kix-scorecard.json` or `kix check -o json`, update any check that expects `<Kind>/<name>` in `resource` on cluster findings from `architecture.monitorSelectorMatchesService`, `architecture.noClusterDomainLiteral`, or `security.noWidenedNetworkPolicy`. Those findings now set `kind` and put only the object's name in `resource`, changing `"resource": "NetworkPolicy/app-default-deny"` to `"kind": "NetworkPolicy", "resource": "app-default-deny"`. Per-policy `info` messages from `security.noWidenedNetworkPolicy` now begin with `NetworkPolicy '<name>'` so the resource kind stays visible in `kix check -v`.
