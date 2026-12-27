+++
kind = "added"
+++
The build now warns, as `library.ruleLevelCapped`, when a cluster defines a scorecard rule with `severity = "error"` and `scorecard.maxDefaultLevel` lowers it. Such a rule does not fail the build under the default cap. To make it fail the build, set its level to `error` in `scorecard.levels`.
