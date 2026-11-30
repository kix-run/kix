# 2026-11-29 · scorecard `ruleOverrides.byRule` · An override for a removed rule is ignored without a warning.

0.10 removed `reliability.hasResourceLimits` and `reliability.hasResourceRequests` (merged into `reliability.boundedResources`). A cluster that still overrides either one gets no error or warning, and the override silently stops working. Refusing unknown rule names in `ruleOverrides.byRule` would turn this, and every future rule removal, into an error.
