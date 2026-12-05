# 2026-12-05 · `kix/packages/experimental/mayastor` · Four mayastor CSI sidecars (five with csi-snapshotter) have no probe, although each can serve a health endpoint.

`reliability.hasLivenessProbe` and `reliability.hasReadinessProbe` warn for csi-provisioner, csi-attacher, and
csi-resizer in the csi-controller Deployment, for csi-driver-registrar in the
csi-node DaemonSet, and for csi-snapshotter when the snapshot API is on.
Mayastor 2.12.2 starts them without `--http-endpoint`, and the package
matches it. The zfs-localpv package passes that flag and probes the same
sidecars. Both mayastor pods run on the host network, so each health port
would be a port on the node. The package accepts both findings for the other
eight containers, which have no health endpoint.
