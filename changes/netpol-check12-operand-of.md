+++
kind = "fixed"
+++
No changes are needed for existing clusters. A `NetworkPolicy` can now set the `kix.run/operand-of` annotation (`"<group>/<Kind>/<name>"`), as a `Service` or `PodDisruptionBudget` can. Use it when the policy selects pods that a controller creates at runtime. Name the resource whose controller creates them: an operator's custom resource, such as `"postgresql.cnpg.io/Cluster/db"`, or your own controller's workload, such as `"apps/Deployment/runner"`. Build validation accepts the policy's `podSelector` when that resource is in the same namespace in the build. Previously, Kix rejected these policies because no workload pod template in the build matched `podSelector`.
