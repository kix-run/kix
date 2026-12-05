# 2026-12-05 · `kix/packages/experimental/descheduler` · The descheduler package copies the memory limit of upstream's chart and leaves out its CPU limit, so `reliability.boundedResources` warns.

The chart of descheduler v0.37.0 sets `limits: cpu: 500m, memory: 256Mi`
(`charts/descheduler/values.yaml`). Upstream's plain Deployment
(`kubernetes/deployment/deployment.yaml`) sets requests only. The package's
default has the chart's memory limit and no CPU limit, and its comment names
only the Deployment. The warning has no `accept` entry, because nothing
upstream stands against a CPU limit.
