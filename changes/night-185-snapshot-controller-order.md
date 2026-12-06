+++
kind = "fixed"
packages = ["experimental/snapshot-controller"]
+++
No configuration changes are needed. Kix now waits for the `snapshot-controller` `Deployment` to be ready before creating `VolumeSnapshot` and `VolumeSnapshotContent` resources, and deletes them before the `Deployment` during pruning. Previously, `snapshot-controller` did not pass its controller setting to those CRD declarations, so pruning both a snapshot and `snapshot-controller` could delete the controller first and leave the snapshot stuck in `Terminating` with its finalizer intact.
