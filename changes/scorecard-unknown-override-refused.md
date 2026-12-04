+++
kind = "error"
id = "K7580"
+++
Remove or rename any entry in `scorecard.ruleOverrides.byRule` that names a rule missing from `scorecard.rules` (for example, replace `reliability.hasResourceLimits` or `reliability.hasResourceRequests`, removed in 0.10.0, with `reliability.boundedResources`). Previously, Kix ignored unknown rule names in `byRule`, so misspelled or removed rule overrides stopped taking effect without warning; Kix now stops the build instead.
