+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload"]
id = "K7504"
permanent = true
+++
Remove any autoscaler targeting a Deployment or StatefulSet whose availability ceiling is `"none"` (`availability.max = "none"` on the workload builder or `meta.availability.max = "none"` on the package), or raise the ceiling if the software safely runs multiple pods at once. Kix now fails the build with `[K7504]` at all availability levels when an autoscaler with a maximum replica count above 1 targets a `"none"`-capped workload, because `"none"` restricts the workload to a single pod and scaled-out pods would run without spread constraints or a `PodDisruptionBudget`.
