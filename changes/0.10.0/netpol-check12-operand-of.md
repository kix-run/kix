+++
kind = "fixed"
+++
No changes are needed for existing clusters. Like a `Service` or `PodDisruptionBudget`, a `NetworkPolicy` that selects pods created at runtime can now set the `kix.run/operand-of` annotation (`"<group>/<Kind>/<name>"`). Set it to the operator custom resource (such as `"postgresql.cnpg.io/Cluster/db"`) or built-in workload (such as `"apps/Deployment/runner"`) in the same namespace that creates those pods. Other kinds fail the build with `[K9077]`. Previously, Kix rejected these policies because `podSelector` matched no pod template in the build.
