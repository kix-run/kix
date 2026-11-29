+++
kind = "fixed"
+++
No changes are needed for existing clusters. A `NetworkPolicy` that selects pods created at runtime can now set the `kix.run/operand-of` annotation (`"<group>/<Kind>/<name>"`), like a `Service` or `PodDisruptionBudget`. Set it to an operator's custom resource (such as `"postgresql.cnpg.io/Cluster/db"`) or a controller workload (such as `"apps/Deployment/runner"`) in the same namespace in the build. Other kinds are refused (see `[K9077]`). Previously, Kix rejected these policies because `podSelector` matched no workload pod template in the build.
