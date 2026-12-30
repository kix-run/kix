+++
kind = "silent"
packages = ["experimental/smartctl-exporter"]
+++
In `smartctl-exporter`, each DaemonSet added with `config.values.extraInstances` now takes the package's `resources`, `tolerations`, and `hostNetwork` where the entry sets none. A group of nodes with other drives then needs only its `config.devices` and its `nodeSelector` or `affinity`. If you already use `extraInstances`, the pods of these DaemonSets restart once, get a memory limit of 64Mi and a CPU limit of 2 cores, and also run on nodes with a `NoSchedule` taint that the entry's `nodeSelector` or `affinity` allows. To keep them off tainted nodes, set `tolerations = [ ]` on the entry. To give them other limits, set `resources` on the entry.
