+++
kind = "added"
library = ["kix.availability.operandProblems"]
+++
Packages whose pods an operator renders can check the placement they put in the custom resource with `kix.availability.operandProblems`, after the user's overrides, and stop the build with the records it returns. It applies the checks the build runs on the Deployments and StatefulSets Kix renders: `[K3077]` when the replicas could share a node or zone, `[K1040]` when the declared zones cannot hold them, and `[K1335]` when the rollout starts surge pods.
