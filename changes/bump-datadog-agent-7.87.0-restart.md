+++
kind = "note"
packages = ["experimental/datadog-agent"]
+++
The first deploy of `datadog-agent` 7.87.0 restarts each node agent pod and each Cluster Agent pod once, because their images change. You do not need to do anything.
