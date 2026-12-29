+++
kind = "error"
id = "K3667"
remove-in = "0.17"
packages = ["experimental/prometheus-default-rules"]
+++

`prometheus-default-rules` now calls its operator dependency `prometheus`, as other packages do. If you set `deps.prometheusOperator` on the instance, rename it to `deps.prometheus`.
