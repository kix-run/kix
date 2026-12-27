+++
kind = "added"
library = ["kix.targetDownExpr"]
+++
`kix.targetDownExpr` returns the PromQL expression for an alert that fires when Prometheus reaches none of an application's targets, including when no target is left. Kix's packages now use it, and their alert rules stay the same.
