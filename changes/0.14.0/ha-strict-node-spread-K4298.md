+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload"]
packages = ["experimental/caddy"]
id = "K4298"
permanent = true
+++
At availability `node` or `zone`, leave `spec.replicas` unset (or set it to 2 or more) on any Deployment or StatefulSet targeted by an autoscaler in the same namespace with a maximum replica count above 1 (any resource with `spec.scaleTargetRef`, such as a `HorizontalPodAutoscaler`, KEDA `ScaledObject`, or KEDA `HTTPScaledObject`, even if built by another instance). On `caddy`, leave `replicas` unset or set it to 2 or more. Kix now fails the build with `[K4298]` when an autoscaled workload sets `spec.replicas` to 0 or 1 at `node` or `zone`. Because Kix derives spread constraints, a `PodDisruptionBudget`, and a no-surge rollout strategy only when `spec.replicas` is unset or at least 2, setting `0` or `1` previously allowed scaled-out pods to share a node without disruption protection.
