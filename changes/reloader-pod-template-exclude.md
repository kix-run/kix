+++
kind = "fixed"
packages = ["experimental/reloader"]
+++
`reloader` now reads the `configmaps.exclude.reloader.stakater.com/reload`, `secrets.exclude.reloader.stakater.com/reload`, and `secretproviderclasses.exclude.reloader.stakater.com/reload` annotations on a pod template. Before, it ignored them when the pod template set `reloader.stakater.com/auto`, so an excluded ConfigMap or Secret still restarted the workload. A workload that sets an exclude annotation on itself keeps its behavior.
