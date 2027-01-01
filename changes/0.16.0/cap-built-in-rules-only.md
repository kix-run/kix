+++
kind = "error"
id = "K5849"
remove-in = "0.17"
removed = true
library = ["scorecard.maxDefaultLevel", "scorecard.rules"]
+++
`scorecard.maxDefaultLevel` no longer lowers the rules that a cluster defines itself in `scorecard.rules`. Under the default cap of `warning`, a finding of your own rule with `severity = "error"` now fails the build with `[K5849]`, where before the build only warned. To keep the warning, set the rule's `severity` to `"warning"`. If you set the level of such a rule to `error` in `scorecard.levels` for this reason, you can remove that entry. The cap still applies to Kix's own rules, also to one that you replace under the same name, and to library and package warnings.
