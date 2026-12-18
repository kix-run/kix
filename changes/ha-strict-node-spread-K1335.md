+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkHelmWorkload", "instances.<namespace>.<instance>.surge"]
id = "K1335"
permanent = true
+++
At availability `node` or `zone`, update any Deployment whose `spec.strategy` allows surge pods during a rollout: remove `spec.strategy` (when Kix derives spread, it sets `maxSurge = 0` and `maxUnavailable = 1`), set `spec.strategy.rollingUpdate.maxSurge = 0`, or set `spec.strategy.type = "Recreate"`. If the Deployment must start new pods before stopping old ones, set `instances.<namespace>.<instance>.surge."Deployment/<name>" = { reason = "..."; }` or pass `surge = { reason = "..."; }` to its workload builder. Kix now stops the build with `[K1335]` when a Deployment with a per-node or per-zone replica limit can surge without a `surge` reason (`maxSurge` above `0`, or unset in a `RollingUpdate` strategy), because extra rollout pods would either stay `Pending` or share a node or zone with running pods. Kix also stops with `[K1335]` if `surge` is not `{ reason; }` with a string `reason`.
