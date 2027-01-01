+++
kind = "added"
packages = ["experimental/openbao"]
+++
`openbao` backs itself up. Give the instance a bucket as `deps.backupBucket`, and a CronJob writes a Raft snapshot there every six hours (`backup.schedule`), with a role that may do only that. A second, suspended CronJob restores the snapshot a person names. The package's notes give the commands. Keep a copy of the `unsealKey` outside the cluster, because a snapshot opens only with the key of its time. With a `prometheus` dependency, an alert fires when the last completed backup is older than `backup.maxAge`, a day by default, or when none has ever completed. The names `kix-backup` in `policies` and in `kubernetesAuth.roles` are now refused.
