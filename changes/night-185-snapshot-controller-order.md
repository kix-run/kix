+++
kind = "fixed"
packages = ["experimental/snapshot-controller"]
+++
No changes are needed. The `snapshot-controller` package named its Deployment as the controller of VolumeSnapshot and VolumeSnapshotContent, but Kix ignored it. A VolumeSnapshot is now created after the snapshot controller is ready and deleted before it, so a prune that removes both no longer leaves the snapshot stuck in `Terminating` on the controller's finalizer.
