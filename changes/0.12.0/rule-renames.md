+++
kind = "silent"
library = ["kix.rules"]
cli = ["kix check"]
+++
Update any script, CI check, or code-scanning tool that filters scorecard findings by rule name to use the new names listed under `[K7580]`. Eleven scorecard rules were renamed without changing what they check or their severity. `kix check` (including `-o json`, `-o yaml`, and `-o sarif`), `kix compliance audit`, and `kix-scorecard.json` now write the new names, so filters that match an old name stop matching without an error. In SARIF output (`kix check -o sarif` and `scorecard-results.sarif`), the rule name is the `ruleId`. Code-scanning tools close alerts under the old ID and open new ones under the new ID, so re-dismiss any alerts you dismissed before. On clusters with findings from a renamed rule, the first build after upgrading updates the `Activation` resource's `kix.run/built-via` annotation once because `kix-scorecard.json` records the new names. No other resources change.
