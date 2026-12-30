+++
kind = "added"
packages = ["cnpg-cluster"]
+++
`cnpg-cluster` with `backup` set adds the alert `CNPGWALArchivingStalled`. It fires when finished WAL segments wait on the primary and none has been archived for `metrics.maxArchiveAge` (15 minutes by default) without a failed attempt, as when the archiver hangs. `CNPGWALArchivingFailing` still covers failed attempts.
