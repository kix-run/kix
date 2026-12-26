+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload", "kix.availability.operandProblems"]
id = "K0523"
permanent = true
+++
Set `spec.replicas` on every Deployment and StatefulSet (and the replica count of any operator-managed workload checked with `kix.availability.operandProblems`) to an integer such as `3`, rather than a floating-point number such as `3.0`. Kix now fails the build with `[K0523]` when a replica count is not an integer. Previously, Kubernetes rounded `3.0` to `3`, while Kix skipped replica-count checks and omitted the derived spread constraints, `PodDisruptionBudget`, and no-surge rollout strategy.
