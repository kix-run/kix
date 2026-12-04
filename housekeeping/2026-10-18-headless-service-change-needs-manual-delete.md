# 2026-10-18 · `kix deploy` · A Service that becomes headless must be deleted by hand before the deploy.

`spec.clusterIP` cannot change once set, so turning a live ClusterIP Service into `clusterIP: None` fails the apply. `kix plan` reports it as a field that cannot be modified, but `kix deploy` re-creates such an object only when it is in the run's orphan set (`cli/kix/src/cluster/scheduler/node.rs`), so a Service the build still manages is not re-created. Hit for `monitoring-system/alertmanager` and `prometheus-server`, which had to be deleted by hand.
