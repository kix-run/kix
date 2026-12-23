+++
kind = "added"
packages = ["cnpg-cluster"]
+++
`cnpg-cluster` adds a `restore` option, which creates the Cluster from the backups in its `backup` store instead of from an empty database. `restore.serverName` names the folder that holds the backups, and `restore.targetTime` restores to a point in time. Without a target time, the restore replays all archived WAL. CloudNativePG restores only when it creates a Cluster, so to go back to a backup, delete the Cluster, set `restore`, and give `backup.serverName` a new, empty folder. The package's header lists the steps.
