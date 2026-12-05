+++
kind = "silent"
packages = ["experimental/descheduler"]
+++
If a `descheduler` instance sets no `resources.limits.cpu`, it now runs with a 500m CPU limit, which throttles it when a pass over a large cluster needs more CPU. To keep running without one, set `resources.limits.cpu = null` on the instance, or set `cluster.defaultLimits.cpu = "none"` for the whole cluster. The limit matches the upstream Helm chart at v0.37.0. Unless the instance already sets `resources.limits.cpu` or the cluster sets `cluster.defaultLimits.cpu = "none"`, the first deploy after upgrading restarts each descheduler pod once.
