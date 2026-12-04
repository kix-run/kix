# 2026-12-04 · `cli/kix/src/cluster/migrate.rs` · The `(holds data)` mark appears on most custom resources a prune deletes.

`may_hold_data` counts every custom resource without a `kix.run/holds-data` annotation as holding data. Chart output and objects an older Kix built carry no annotation, so a ServiceMonitor, a PrometheusRule, or a cert-manager Certificate gets `(holds data)` in `kix plan`, `kix diff`, the `kix deploy --prune` confirmation, and `kix gc`. On a typical prune most marked lines hold no data, so the mark on a real database or volume is easy to miss.
