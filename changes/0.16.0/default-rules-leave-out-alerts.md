+++
kind = "added"
packages = ["experimental/prometheus-default-rules"]
+++

`prometheus-default-rules` can leave out a single alert: set `ruleOverrides.<alert>.enabled = false`. Use it for an alert that cannot fire on your cluster, because nothing collects the series it reads.
