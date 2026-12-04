+++
kind = "error"
id = "K7580"
+++
Remove or rename any rule override that names a rule missing from both `scorecard.rules` and the built-in `kix.rules`. This covers the rule names under `scorecard.ruleOverrides.byRule` and the rule patterns under `byNamespace` and `byOwner`. For example, replace `reliability.hasResourceLimits` or `reliability.hasResourceRequests`, removed in 0.10.0, with `reliability.boundedResources`. Previously, Kix ignored unknown rule names, so a misspelled or removed rule's override stopped taking effect without warning. Kix now stops the build instead.
