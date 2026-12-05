+++
kind = "changed"
packages = ["experimental/descheduler"]
+++
`descheduler` now sets a default CPU limit of `500m`, matching the upstream chart at v0.37.0. The descheduler pod restarts once on the first deploy after upgrading. To keep running without a CPU limit, set `resources.limits.cpu = null` on the instance.
