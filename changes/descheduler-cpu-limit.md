+++
kind = "changed"
packages = ["experimental/descheduler"]
+++
`descheduler` (`packages.experimental.descheduler`) needs no configuration changes. It now sets `resources.limits.cpu` to `"500m"` by default, matching the upstream v0.37.0 Helm chart and clearing the `reliability.hasCpuLimit` warning in `kix check`. To keep running an instance without a CPU limit, set `resources.limits.cpu = null` in its `config`. Unless the instance already sets `resources.limits.cpu` or the cluster sets `cluster.defaultLimits.cpu = "none"`, the first deploy after upgrading restarts each descheduler pod once.
