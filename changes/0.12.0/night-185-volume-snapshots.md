+++
kind = "changed"
+++
If your cluster defines `VolumeSnapshot` or `VolumeSnapshotContent` resources (`snapshot.storage.k8s.io`), run `kix deploy` with your current configuration once after upgrading, before you change `spec.source`. That first deploy records `spec.source` so later changes delete and recreate the resource instead of updating it in place. Kix now also marks both kinds as holding data, so `kix plan`, `kix diff`, `kix deploy`, `kix rollback`, and `kix gc` label them `(holds data)` when removed. Replacing a `VolumeSnapshot`, or replacing a `VolumeSnapshotContent` whose `spec.deletionPolicy` is `Delete`, deletes snapshot data, so `kix plan` exits `3` and `kix deploy` and `kix rollback` require `--accept-migrations`.
