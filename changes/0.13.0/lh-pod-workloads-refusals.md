+++
kind = "error"
id = "K1147"
permanent = true
library = ["scope.mkJob", "scope.mkCronJob", "scope.mkDeployment", "scope.mkStatefulSet", "scope.mkDaemonSet"]
+++
Declare any container port named by a probe in `scope.mkJob` or `scope.mkCronJob` (with `kix.port` in `ports`, or use a numeric port), and pass tracked same-namespace references (`.out.name` or `kix.untrackedRef`) for every `Secret` and `ConfigMap` in a workload's `projected` volumes. Both checks now fail the build with `[K1147]`. Previously, `scope.mkJob` and `scope.mkCronJob` skipped named-port validation on `livenessProbe`, `readinessProbe`, and `startupProbe` (which `scope.mkDeployment`, `scope.mkStatefulSet`, and `scope.mkDaemonSet` already enforced), and workload builders did not check `Secret` and `ConfigMap` sources inside `projected` volumes for plain-string or cross-namespace references.
