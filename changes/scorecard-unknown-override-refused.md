+++
kind = "error"
id = "K7580"
+++
The build now fails when `scorecard.ruleOverrides.byRule` names a rule that `scorecard.rules` does not define. Before, such an override did nothing, so an override for a rule that a release removed, such as `reliability.hasResourceLimits`, stopped working without a warning. Remove the override, or rename it to the rule that replaced it (`reliability.boundedResources` for the two rules removed in 0.10).
