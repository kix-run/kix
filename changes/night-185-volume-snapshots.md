+++
kind = "changed"
+++
If your cluster defines `VolumeSnapshot` or `VolumeSnapshotContent` resources (`snapshot.storage.k8s.io`), deploy your current configuration once after upgrading Kix before changing `spec.source`. That first deploy records `spec.source` so later changes delete and recreate the resource instead of updating it in place. Kix also now marks both kinds as holding data, showing `(holds data)` when they are removed in `kix plan`, `kix diff`, `kix deploy`, `kix rollback`, and `kix gc`. Replacing a `VolumeSnapshot`, or a `VolumeSnapshotContent` with `spec.deletionPolicy` set to `Delete`, deletes snapshot data, so `kix plan` exits `3` and `kix deploy` and `kix rollback` require `--accept-migrations`.
