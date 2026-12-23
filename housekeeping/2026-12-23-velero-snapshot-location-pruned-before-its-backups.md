# 2026-12-23 · `kix/packages/experimental/velero` · Changing Velero from volume snapshots to CSI removes the snapshot location that older backups need.

`kix deploy --prune` deletes the `VolumeSnapshotLocation` once the definition
no longer has it. Backups in the bucket still refer to it. Velero then cannot
delete them ("error getting volume snapshot location default"), and their EC2
snapshots stay and cost money until someone deletes them by hand. The Velero
guide now gives the order that works, but neither the plan nor the deploy says
anything. Kix also deletes a Backup object that left the definition, but Velero
creates it again from the bucket within minutes, where `kix status` does not
show it.

Options:

1. Build the location with `whenRemoved = "keep"`. Older backups keep working.
   Velero uses a location it finds without being told, so volumes that are not
   CSI volumes would still get snapshots after the user removed the option.
2. Let the plan warn when a pruned `VolumeSnapshotLocation` is one that a
   Backup on the cluster names in `spec.volumeSnapshotLocations`. This is right
   in every case, but the plan has no way for a package to state such a check.

Option 2 is better if another package needs the same check. A rule for Velero
alone does not belong in the CLI.
