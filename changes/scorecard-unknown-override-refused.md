+++
kind = "error"
id = "K7580"
+++
Remove or rename any entry in `scorecard.ruleOverrides` (`byRule`, `byNamespace`, or `byOwner`) whose rule name or pattern matches no rule in `scorecard.rules` or `kix.rules`. For example, replace `reliability.hasResourceLimits` or `reliability.hasResourceRequests` (removed in Kix 0.10.0) with `reliability.boundedResources`. Previously, Kix ignored unknown rule overrides, so a misspelled or removed rule's override had no effect. Kix now stops the build instead.
