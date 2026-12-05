+++
kind = "changed"
cli = ["kix plan", "kix deploy", "kix rollback"]
+++
No configuration changes or extra flags are needed. When pruning deletes resources that hold or may hold data (unless Kix knows the data stays on the cluster, such as a PersistentVolumeClaim bound to a PersistentVolume with reclaim policy `Retain`), text and Markdown plans from `kix plan`, `kix deploy`, and `kix rollback` now start with a `This deploy deletes data` section listing each resource and what happens to its data. `kix deploy` and `kix rollback` repeat those resource names right before the confirmation prompt (and still print that line with `--yes`) and again when pruning starts. The Kix operator logs the same warning line and emits its `PruneStart` Kubernetes Event as a `Warning`.
