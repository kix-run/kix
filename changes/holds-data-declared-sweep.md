+++
kind = "note"
packages = ["experimental/cdi", "experimental/external-secrets", "experimental/infisical-operator", "experimental/tailscale", "experimental/velero", "experimental/volsync", "experimental/zfs-localpv"]
+++
Every custom resource kind that these packages define now says whether its objects hold data. A CDI `DataVolume`, a VolSync `ReplicationDestination`, and a `ZFSVolume`, `ZFSSnapshot`, and `ZFSBackup` hold data. The other kinds of these packages hold none, such as an `ExternalSecret`, a Velero `Backup` or `Schedule`, and a Tailscale `Connector`. `kix plan`, `kix diff`, `kix deploy --prune`, and `kix gc` no longer mark a delete of those objects `(holds data)`. You do not need to change anything. The first deploy after you upgrade applies each custom resource of these kinds once more to add the `kix.run/holds-data` annotation, along with the objects that depend on them. No pod restarts and no Job runs again.
