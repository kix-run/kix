+++
kind = "fixed"
library = ["namespaces", "networkPolicy"]
+++
A build no longer fails with "is not allowed to refer to a store path" when a package depends on a Service in a namespace that has a `resourceQuota` or a `limitRange`, and Kix writes the network policies there. The settings can come from the cluster or from its platform's interface.
