+++
kind = "fixed"
library = ["scope.mkDeployment", "scope.mkStatefulSet"]
+++
No configuration changes are needed. At availability `node` or `zone`, a Deployment whose `spec.strategy` is `null`, `{ }`, or `{ type = "RollingUpdate"; }` now receives Kix's derived no-surge rollout strategy (`maxSurge = 0`, `maxUnavailable = 1`) instead of failing the build with `[K1335]`. Likewise, a pod template whose `topologySpreadConstraints` is `null` now receives Kix's derived spread constraints instead of failing with `[K3077]`.
