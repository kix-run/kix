+++
kind = "changed"
packages = ["victoria-metrics-alert"]
+++
`victoria-metrics-alert` runs vmalert 1.157.0, which stops a rule query after the rule group's evaluation interval. Before, a query whose response stalled could block its rule group forever. A rule group whose queries take longer than its interval now fails that evaluation with an error. To give the queries more time, set `extraArgs."datasource.queryTimeout"` on the package.
