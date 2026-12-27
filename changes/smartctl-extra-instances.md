+++
kind = "changed"
packages = ["experimental/smartctl-exporter"]
+++
In `smartctl-exporter`, each DaemonSet added with `config.values.extraInstances` now takes the package's `resources`, `tolerations`, and `hostNetwork` where the entry sets none, so a group of nodes with other drives needs only its `config.devices` and its `nodeSelector` or `affinity`. Before, the chart gave these DaemonSets no resource requests or limits and no tolerations. Clusters that set these values on the entry render the same.
