+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload"]
packages = ["experimental/caddy"]
id = "K4298"
permanent = true
+++
At availability `node` or `zone`, leave `spec.replicas` unset on a Deployment or StatefulSet that an autoscaler in the same namespace scales, whichever instance builds it (any object with `spec.scaleTargetRef`, such as a HorizontalPodAutoscaler, a KEDA ScaledObject, or a KEDA HTTPScaledObject, whose maximum is above 1), or set it to 2 or more. For the `caddy` package, set `replicas` to 2 or more. Kix now stops the build with `[K4298]` when such a workload sets `spec.replicas` to 0 or 1, because Kix keeps replicas on separate nodes or zones only for a workload with 2 or more replicas or with `spec.replicas` unset, so the replicas the autoscaler added could share a node, with no budget and a rollout that surges.
