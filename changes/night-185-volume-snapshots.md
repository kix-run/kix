+++
kind = "changed"
+++
Kix now counts a VolumeSnapshot and a VolumeSnapshotContent as holding data, and replaces one when a build changes its `spec.source`. A deploy that deletes a VolumeSnapshot, or a VolumeSnapshotContent whose `deletionPolicy` is `Delete`, lists it under `This deploy deletes data`, and replacing one needs `--accept-migrations`.
