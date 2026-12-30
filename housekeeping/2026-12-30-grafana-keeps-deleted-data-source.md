# 2026-12-30 · `kix/packages/stable/grafana` · Grafana keeps a data source after its ConfigMap is deleted.

When a ConfigMap with the label `grafana_datasource` is deleted, the sidecar
removes its file and reloads the data sources, but Grafana still lists the data
source. Grafana removes one that is missing from the files only when the file
sets `prune: true` or lists it under `deleteDatasources`. A deleted dashboard
does go away. Seen on kind with Grafana's data source files as users write
them today. Say this where the package describes the label, or test `prune`
in the example.
