+++
kind = "changed"
+++
The `eks` flavor now sets `cluster.roles.snapshotController.binding` to `"absent"`, because a new EKS cluster has no volume snapshot API. To use volume snapshots, add a `snapshot-controller` instance.
