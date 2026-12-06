+++
kind = "silent"
packages = ["experimental/descheduler"]
+++
To keep `descheduler` running without a CPU limit, set `resources.limits.cpu = null` on the instance, or set `cluster.defaultLimits.cpu = "none"` for the whole cluster. `descheduler` previously set no CPU limit and now defaults `resources.limits.cpu` to `"500m"`, matching the upstream Helm chart at v0.37.0. Kubernetes throttles the container when a descheduler run needs more than `500m` CPU, such as on a large cluster. Instances that already set `resources.limits.cpu` and clusters with `cluster.defaultLimits.cpu = "none"` are unchanged. Otherwise, the first deploy after upgrading restarts each descheduler pod once.
