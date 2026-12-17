+++
kind = "added"
library = ["scope.createdPods"]
+++
No action is needed unless a package keeps a stub workload that never runs only so a `Service`, network policy, or `PodDisruptionBudget` selector passes validation. Packages can now declare labels for pods that nothing in the build creates, such as pods started with `kubectl`, by setting `runners = scope.createdPods { labels = { app = "runner"; }; };` in `build` and selecting `self.runners.out.labels`. Selector validation (including `[K7410]` on network policies) matches those labels in the instance's namespace just like a pod template, so you can remove the stub workload.
