+++
kind = "changed"
packages = ["cnpg-cluster"]
+++
`cnpg-cluster` compresses WAL segments and base backups with lz4 when `backup` is set. They were stored uncompressed, so a segment that `archive_timeout` closed nearly empty still took 16 MiB of object storage. A restore reads both forms, so an existing archive needs no action. To keep another method, set `backup.extraSpec.configuration.wal.compression` or `backup.extraSpec.configuration.data.compression`.
