+++
kind = "added"
library = ["kix.availability.operandProblems"]
+++
No changes are required for existing cluster definitions. Authors of operator-backed packages can now call `kix.availability.operandProblems` with a custom resource's final replica count, pod placement, and rollout strategy (after user overrides), and pass any returned errors to `scope.fail`. The helper runs the same availability checks that Kix runs on built-in Deployments and StatefulSets: `[K0523]` for a non-integer replica count, `[K3077]` when replicas could share a node or zone, `[K1335]` when a Deployment rollout allows surge pods, and `[K1040]` when the declared availability zones cannot fit all replicas.
