+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkHelmWorkload", "instances.<namespace>.<instance>.surge"]
id = "K1335"
permanent = true
+++
At availability `node` or `zone`, Kix refuses a Deployment whose `spec.strategy` can start pods above the replica count during a rollout: `maxSurge` above 0, or unset in a `RollingUpdate` strategy, because a surge can put an old and a new pod on one node. Remove `spec.strategy` and Kix sets `maxSurge = 0` and `maxUnavailable = 1`, or set `maxSurge = 0` or `type = "Recreate"`. If the Deployment must surge, set `surge = { reason = "..."; }` on its builder call or `instances.<namespace>.<instance>.surge."Deployment/<name>"`. Kix also refuses a `surge` that is not `{ reason; }` with a string reason.
