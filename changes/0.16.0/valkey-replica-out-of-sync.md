+++
kind = "added"
packages = ["valkey"]
+++
`valkey` with Sentinel has a new alert, `ValkeyReplicaOutOfSync`. It fires when a replica has not been in sync with the primary for 5 minutes, and names the pod. `ValkeyReplicasMissing` could miss a replica that keeps starting its full copy of the data again, because the primary counts such a replica as connected.
