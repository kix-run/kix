+++
kind = "error"
id = "K1272"
library = ["kix.rules", "scorecard.levels", "scorecard.exceptions", "kix.scorecard.effectiveSeverity", "scope.mkResource", "scope.mkDeployment", "scope.mkStatefulSet", "scope.mkDaemonSet", "scope.helm.importChart", "kix.helmChart"]
cli = ["kix check"]
+++
Replace `reliability.hasProbes` and `reliability.boundedResources` in `scorecard.levels`, `scorecard.exceptions`, package `accept` entries, and `kix.scorecard.effectiveSeverity` calls. `reliability.hasProbes` is now `reliability.hasLivenessProbe` and `reliability.hasReadinessProbe`, and `reliability.boundedResources` is now `reliability.hasCpuRequest`, `reliability.hasMemoryRequest`, `reliability.hasCpuLimit`, and `reliability.hasMemoryLimit`. Using either old name (or `reliability.hasResourceRequests` or `reliability.hasResourceLimits`, removed in Kix 0.10.0) stops the build with `[K1272]` and lists the replacement rules. Wildcard patterns such as `reliability.*` still match and need no changes.

Previously, each of those two rules checked multiple fields on a container, so accepting one missing probe or resource setting hid any others on the same container. Each rule now checks a single field; a container missing several fields produces one finding per missing field and names the field to set. In `scorecard.levels` (and level overrides in `scorecard.exceptions`), apply the old setting to each replacement rule. In package `accept` entries (and `accept = true` exceptions), list only the rules that report a finding for that container. `reliability.hasCpuLimit` and `reliability.hasMemoryLimit` still skip checks when the corresponding `cluster.defaultLimits` field is `"none"`.

Update any script, CI check, or code-scanning tool that filters `kix check` (including `-o json`, `-o yaml`, and `-o sarif`), `kix compliance audit`, or `kix-scorecard.json` by rule name to use the new names. On clusters with findings from these rules, the first build after upgrading updates the `Activation` resource's `kix.run/built-via` annotation once because `kix-scorecard.json` changes.
