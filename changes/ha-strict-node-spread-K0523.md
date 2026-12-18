+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload", "kix.availability.operandProblems"]
id = "K0523"
permanent = true
+++
Write a Deployment's or StatefulSet's `spec.replicas` as an integer, such as `3`. Kix now stops the build with `[K0523]` when it is a number with a fraction part, such as `3.0`. Kubernetes accepted it as 3, but Kix read no replica count from it, so the workload got no per-node or per-zone limit, no `PodDisruptionBudget`, and no rollout without surge pods.
