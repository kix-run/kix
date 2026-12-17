# 2026-12-16 · `kix/packages/experimental/db-operator/` · The vendored db-operator ClusterRole grants `cronjob` in group `batch`, which does not exist.

Kubernetes names the resource `cronjobs`. The rule grants nothing, and no other rule in the role grants `cronjobs`, so the operator gets "forbidden" if it ever reads or creates a CronJob. The mistake is upstream, in the role that `scripts/vendor-crds.py` copies unchanged. Check what db-operator does with CronJobs, then report it upstream.
