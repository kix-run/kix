+++
kind = "error"
library = ["scope.mkDeployment", "scope.mkStatefulSet", "scope.mkHelmWorkload"]
id = "K7504"
permanent = true
+++
Remove an autoscaler that scales a Deployment or StatefulSet with the ceiling `none` (`availability.max = "none"` on its builder call or `meta.availability.max = "none"` on its package), or remove the ceiling if the program can run several pods at once. Kix now stops the build with `[K7504]` in that case, at any availability level, because the ceiling says one pod at a time and the pods the autoscaler added ran with no spread and no `PodDisruptionBudget`.
