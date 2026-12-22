+++
kind = "note"
packages = ["experimental/datadog-operator", "experimental/datadog-agent"]
+++
The first deploy of `datadog-operator` 1.33.0 restarts the operator, and the operator then restarts the Cluster Agent once and each node agent once or twice. The last of these restarts can start about two minutes after `kix deploy` finishes, because the new operator first waits for the old operator's leader lease to expire. They need no action from you.
