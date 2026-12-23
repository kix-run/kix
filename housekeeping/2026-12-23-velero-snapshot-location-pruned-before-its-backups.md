# 2026-12-23 · `kix/packages/experimental/velero` · Changing Velero from volume snapshots to CSI removes the snapshot location that older backups need.

`kix deploy --prune` deletes the `VolumeSnapshotLocation` once the definition
no longer has it. Backups in the bucket still refer to it. Velero then cannot
delete them ("error getting volume snapshot location default"), and their EC2
snapshots stay and cost money until someone deletes them by hand. Neither the
plan nor the Velero page says so. Kix also deletes a Backup object that left
the definition, but Velero creates it again from the bucket within minutes,
where `kix status` does not show it.
