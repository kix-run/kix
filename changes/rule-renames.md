+++
kind = "silent"
library = ["kix.rules"]
cli = ["kix check"]
+++
Update anything that reads a scorecard rule's name from Kix's output. Eleven scorecard rules have new names, which the `[K7580]` entry lists, and nothing fails when a script still looks for an old one. `kix check`, `kix check -o json`, and `kix check -o sarif` print the new names, so a script that filters findings by rule name stops matching. In SARIF the name is the rule id, so a code-scanning service closes the alerts of the old rule and opens new ones under the new name, and a dismissed alert comes back. What each rule checks and its level are unchanged. On a cluster whose scorecard reports a finding of a renamed rule, the first build after the upgrade changes the `kix.run/built-via` annotation of the Activation once, because the scorecard report it records holds the new names. No other object changes.
