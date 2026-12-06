+++
kind = "changed"
+++
If your cluster builds `VolumeSnapshot` or `VolumeSnapshotContent` resources, deploy your current configuration once after upgrading before changing `spec.source`. Kix now marks `VolumeSnapshot` and `VolumeSnapshotContent` (`snapshot.storage.k8s.io`) as holding data, labels removed ones `(holds data)` in `kix plan`, `kix diff`, `kix deploy`, `kix rollback`, and `kix gc`, and deletes and recreates them when a build changes `spec.source`. Replacing a `VolumeSnapshot`, or a `VolumeSnapshotContent` with `spec.deletionPolicy` set to `Delete`, deletes snapshot data, so `kix plan` exits `3` and `kix deploy` and `kix rollback` require `--accept-migrations`.
