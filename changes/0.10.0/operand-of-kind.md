+++
kind = "error"
id = "K9077"
permanent = true
+++
If a build fails with `[K9077]`, update `kix.run/operand-of` on the reported `Service`, `NetworkPolicy`, or `PodDisruptionBudget`. Set `<group>/<Kind>/<name>` to the custom resource or built-in workload in the same namespace that creates the selected pods at runtime, including its API group (for example, `"postgresql.cnpg.io/Cluster/db"` or `"apps/Deployment/runner"`). Earlier releases accepted any resource in the namespace, such as a `ConfigMap` or the policy itself, which let mistyped selectors pass validation without matching any pods.
