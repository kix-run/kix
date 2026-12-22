+++
kind = "note"
packages = ["experimental/datadog-agent"]
+++
The first deploy of `datadog-agent` 7.87.0 restarts each node agent pod and each Cluster Agent pod once, because their images change. The restart needs no action from you.
