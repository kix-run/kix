+++
kind = "fixed"
library = ["scope.mkDeployment", "scope.mkStatefulSet"]
+++
At availability `node` or `zone`, a Deployment whose `spec.strategy` only restates the Kubernetes default (`null`, `{ }`, or `{ type = "RollingUpdate"; }`) now gets the rollout Kix derives, which starts no surge pod, instead of failing the build with `[K1335]`. A pod template whose `topologySpreadConstraints` is `null` now gets the derived spread instead of failing with `[K3077]`.
